/*
 * dswrite: send the data service one WRITE of exactly the shape you give it.
 *
 * The in-kernel client only ever sends shapes that are valid (it declines the
 * rest to the MDS), so nothing it does can show that the *service* refuses a
 * request that is not: a frame that does not start where its request does, a
 * frame that is not the request rounded up to a block, a request that ends
 * inside a block short of the end of the file, a range that wraps. Those are
 * the invariants that keep every extent key a whole number of blocks
 * (doc/gotchas.md 52), and they are enforced on the server because the peer is
 * not trusted. This sends them, with AUTH_UNIX as root, the way a peer would.
 *
 *   dswrite <host> <port> <fh-hex> <req_off> <req_len> <unit_off> <unit_len> \
 *           <codec> <stable> <payload-file>
 *
 * <fh-hex> is the NFS file handle of the file (the client's layout_fh debugfs
 * file prints it while the file is open). The payload is sent as it is: for
 * bcachefs-zstd that is a little-endian u32 length and then one zstd frame
 * whose declared content size is <unit_len>.
 *
 * Prints "status=<n> committed=<n>" and exits 0 whatever the status is - the
 * caller judges it; exits non-zero only if the call itself failed. Status 0 is
 * stored, -61 (-ENODATA) is "not served encoded".
 *
 * Not a production tool.
 */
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

int main(int argc, char **argv)
{
	struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM };
	struct addrinfo *res = NULL;
	struct sockaddr_in sin;
	struct timeval tv = { .tv_sec = 30, .tv_usec = 0 };
	struct wargs a;
	struct wreply r;
	char fh[ENCODED_DS_MAX_FH];
	enum clnt_stat status;
	CLIENT *clnt;
	char portstr[16];
	int fd = RPC_ANYSOCK;
	int rc;

	if (argc != 11) {
		fprintf(stderr, "usage: dswrite <host> <port> <fh-hex> <req_off> "
			"<req_len> <unit_off> <unit_len> <codec> <stable> <payload-file>\n");
		return 2;
	}

	memset(&a, 0, sizeof(a));
	memset(&r, 0, sizeof(r));
	a.fh = fh;
	if (unhex(argv[3], fh, sizeof(fh), &a.fh_len)) {
		fprintf(stderr, "dswrite: bad file handle\n");
		return 2;
	}
	a.req_off	= strtoull(argv[4], NULL, 0);
	a.req_len	= strtoull(argv[5], NULL, 0);
	a.unit_off	= strtoull(argv[6], NULL, 0);
	a.unit_len	= strtoull(argv[7], NULL, 0);
	a.codec		= strtoul(argv[8], NULL, 0);
	a.stable	= strtoul(argv[9], NULL, 0);
	a.payload	= slurp(argv[10], &a.payload_len);
	if (!a.payload) {
		fprintf(stderr, "dswrite: cannot read %s\n", argv[10]);
		return 2;
	}

	snprintf(portstr, sizeof(portstr), "%s", argv[2]);
	rc = getaddrinfo(argv[1], portstr, &hints, &res);
	if (rc != 0 || !res) {
		fprintf(stderr, "dswrite: cannot resolve %s\n", argv[1]);
		return 2;
	}
	sin = *(struct sockaddr_in *)res->ai_addr;
	freeaddrinfo(res);

	clnt = clnttcp_create(&sin, ENCODED_DS_PROGRAM, ENCODED_DS_VERSION,
			      &fd, 0, 0);
	if (!clnt) {
		clnt_pcreateerror("dswrite: clnttcp_create");
		return 1;
	}
	clnt->cl_auth = authunix_create_default();

	status = clnt_call(clnt, ENCODED_DS_WRITE,
			   (xdrproc_t)xdr_wargs, (char *)&a,
			   (xdrproc_t)xdr_wreply, (char *)&r, tv);
	if (status != RPC_SUCCESS) {
		clnt_perror(clnt, "dswrite: WRITE");
		clnt_destroy(clnt);
		return 1;
	}
	clnt_destroy(clnt);
	printf("status=%d committed=%u\n", r.status, r.committed);
	return 0;
}
