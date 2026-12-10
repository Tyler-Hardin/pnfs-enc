/*
 * dsrace: send the data service two WRITEs to the same file at once, many times.
 *
 * Two writers whose requests end inside the same block are the case the
 * server's inode lock is for (doc/gotchas.md 52): each makes a key that reaches
 * to the block's end with zeros, so each is correct only if nothing else changes
 * the file between its tail check and its key. A write that ends inside a block
 * therefore takes i_rwsem exclusively. The in-kernel client cannot be made to
 * race itself like this - it serialises a file's writeback - so the peers here
 * are two connections of a forger, started together on a barrier.
 *
 *   dsrace <host> <port> <fh-file> <writer-a> <writer-b>
 *
 * <fh-file> holds one NFS file handle in hex per line (the client's layout_fh
 * debugfs file prints it while a file is open); for every line the two writers
 * each send one WRITE to that file, at the same moment. A writer is
 *
 *   <req_off>:<req_len>:<unit_off>:<unit_len>:<payload-file>
 *
 * with the meaning dswrite.c gives the numbers; the payload is sent as it is,
 * codec 0, UNSTABLE. Prints "<line> <status-a> <status-b>" per handle, one
 * line each, in order; status 0 is stored, -61 (-ENODATA) is "not served
 * encoded", 999 is "the call itself failed".
 *
 * Not a production tool.
 */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <netdb.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <rpc/rpc.h>

#define ENCODED_DS_PROGRAM	0x2000BC01u
/* Must track ENCODED_DS_VERSION in include/linux/encoded_extent_ds.h. */
#define ENCODED_DS_VERSION	3
#define ENCODED_DS_WRITE	3
#define ENCODED_DS_MAX_FH	128
#define ENCODED_DS_MAX_PAYLOAD	(2u << 20)

struct wargs {
	char		*fh;
	u_int		fh_len;
	uint64_t	req_off, req_len, unit_off, unit_len;
	u_int		codec, stable;
	char		*payload;
	u_int		payload_len;
};

struct wreply {
	int32_t		status;
	u_int		committed;
	char		verf[8];
};

struct job {
	struct wargs	a;
	struct wreply	r;
	int		failed;
};

static struct sockaddr_in sin;
static pthread_barrier_t barrier;

static bool_t xdr_wargs(XDR *x, struct wargs *a)
{
	return xdr_bytes(x, &a->fh, &a->fh_len, ENCODED_DS_MAX_FH) &&
	       xdr_uint64_t(x, &a->req_off) &&
	       xdr_uint64_t(x, &a->req_len) &&
	       xdr_uint64_t(x, &a->unit_off) &&
	       xdr_uint64_t(x, &a->unit_len) &&
	       xdr_u_int(x, &a->codec) &&
	       xdr_u_int(x, &a->stable) &&
	       xdr_bytes(x, &a->payload, &a->payload_len, ENCODED_DS_MAX_PAYLOAD);
}

static bool_t xdr_wreply(XDR *x, struct wreply *r)
{
	char *v = r->verf;

	return xdr_int32_t(x, &r->status) &&
	       xdr_u_int(x, &r->committed) &&
	       xdr_opaque(x, v, sizeof(r->verf));
}

static int unhex(const char *s, char *out, u_int max, u_int *len)
{
	size_t n = strlen(s), i;

	if (n % 2 || n / 2 > max)
		return -1;
	for (i = 0; i < n / 2; i++) {
		unsigned int b;

		if (sscanf(s + 2 * i, "%2x", &b) != 1)
			return -1;
		out[i] = (char)b;
	}
	*len = n / 2;
	return 0;
}

static char *slurp(const char *path, u_int *len)
{
	FILE *f = fopen(path, "rb");
	char *buf;
	long n;

	if (!f)
		return NULL;
	fseek(f, 0, SEEK_END);
	n = ftell(f);
	fseek(f, 0, SEEK_SET);
	buf = malloc(n ? n : 1);
	if (!buf || fread(buf, 1, n, f) != (size_t)n) {
		fclose(f);
		return NULL;
	}
	fclose(f);
	*len = n;
	return buf;
}

/* Both connections are made before either call is sent, so the two WRITEs
 * leave together; what is raced is the service, not the connect. */
static void *writer(void *p)
{
	struct job *j = p;
	struct timeval tv = { .tv_sec = 30, .tv_usec = 0 };
	int fd = RPC_ANYSOCK;
	CLIENT *clnt = clnttcp_create(&sin, ENCODED_DS_PROGRAM,
				      ENCODED_DS_VERSION, &fd, 0, 0);

	if (clnt)
		clnt->cl_auth = authunix_create_default();
	pthread_barrier_wait(&barrier);
	if (!clnt) {
		j->failed = 1;
		return NULL;
	}
	if (clnt_call(clnt, ENCODED_DS_WRITE,
		      (xdrproc_t)xdr_wargs, (char *)&j->a,
		      (xdrproc_t)xdr_wreply, (char *)&j->r, tv) != RPC_SUCCESS)
		j->failed = 1;
	clnt_destroy(clnt);
	return NULL;
}

/* <req_off>:<req_len>:<unit_off>:<unit_len>:<payload-file> */
static int parse_writer(struct job *j, const char *spec, const char *fh_hex,
			char *fhbuf)
{
	char buf[512], *t[5], *save = NULL, *q;
	int n = 0;

	snprintf(buf, sizeof(buf), "%s", spec);
	for (q = strtok_r(buf, ":", &save); q && n < 5; q = strtok_r(NULL, ":", &save))
		t[n++] = q;
	if (n != 5)
		return -1;

	memset(j, 0, sizeof(*j));
	j->a.fh = fhbuf;
	if (unhex(fh_hex, fhbuf, ENCODED_DS_MAX_FH, &j->a.fh_len))
		return -1;
	j->a.req_off	= strtoull(t[0], NULL, 0);
	j->a.req_len	= strtoull(t[1], NULL, 0);
	j->a.unit_off	= strtoull(t[2], NULL, 0);
	j->a.unit_len	= strtoull(t[3], NULL, 0);
	j->a.payload	= slurp(t[4], &j->a.payload_len);
	return j->a.payload ? 0 : -1;
}

int main(int argc, char **argv)
{
	struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM };
	struct addrinfo *res = NULL;
	char line[512];
	FILE *f;
	int i = 0;

	if (argc != 6) {
		fprintf(stderr, "usage: dsrace <host> <port> <fh-file> <writer-a> "
			"<writer-b>\n");
		return 2;
	}
	if (getaddrinfo(argv[1], argv[2], &hints, &res) || !res) {
		fprintf(stderr, "dsrace: cannot resolve %s\n", argv[1]);
		return 2;
	}
	sin = *(struct sockaddr_in *)res->ai_addr;
	freeaddrinfo(res);

	f = fopen(argv[3], "r");
	if (!f) {
		fprintf(stderr, "dsrace: cannot read %s\n", argv[3]);
		return 2;
	}

	while (fgets(line, sizeof(line), f)) {
		char fh_a[ENCODED_DS_MAX_FH], fh_b[ENCODED_DS_MAX_FH];
		struct job a, b;
		pthread_t ta, tb;

		line[strcspn(line, "\n")] = 0;
		if (!*line)
			continue;
		if (parse_writer(&a, argv[4], line, fh_a) ||
		    parse_writer(&b, argv[5], line, fh_b)) {
			fprintf(stderr, "dsrace: bad writer or handle on line %d\n", i);
			return 2;
		}
		pthread_barrier_init(&barrier, NULL, 2);
		pthread_create(&ta, NULL, writer, &a);
		pthread_create(&tb, NULL, writer, &b);
		pthread_join(ta, NULL);
		pthread_join(tb, NULL);
		pthread_barrier_destroy(&barrier);
		printf("%d %d %d\n", i++, a.failed ? 999 : a.r.status,
		       b.failed ? 999 : b.r.status);
		free(a.a.payload);
		free(b.a.payload);
	}
	fclose(f);
	return 0;
}
