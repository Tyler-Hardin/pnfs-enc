// Model-based file checker for the encoded-extent tests: what a file's bytes
// are through read(2) and through mmap(2), at its tail in particular.
//
//   mmaptail gen    FILE TOTAL SEG...     write TOTAL bytes of the model, one write(2), fsync
//   mmaptail check  FILE TOTAL SEG...     verify the file against the model, two ways
//   mmaptail mwrite FILE START END SEED   through a shared mapping: bytes [START,END)
//                                         get pattern SEED, and the bytes between the end
//                                         of the file and the end of its last page get 0xEE
//                                         (a store past EOF in the last page is legal and
//                                         must never reach the file); msync(MS_SYNC)
//   mmaptail trunc  FILE SIZE             ftruncate
//
// A SEG is "a:b:seed": file bytes [a,b) are pattern(seed) - or zero for seed 0. The
// model is the segments laid over a zero file of TOTAL bytes, later segments winning.
//
// `check` verifies, and says which of these failed:
//   - st_size == TOTAL;
//   - a read(2) of the whole file, in a few chunk sizes, equals the model, and a read at
//     EOF returns 0;
//   - a PROT_READ shared mapping of the file up to the end of its last page equals the
//     model for [0,TOTAL) and is ZERO from TOTAL to the end of that page;
//   - touching the page after that one is SIGBUS.
// Exit 0 = all of it held; 1 = a mismatch (the first few are printed); 2 = usage/system.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define PG 4096UL

struct seg { uint64_t a, b; unsigned seed; };
static struct seg segs[64];
static int nsegs;

// Never zero, so that "zero" and "pattern" cannot be confused; depends on the
// position, so that a block served from the wrong offset does not pass.
static inline uint8_t pat(uint64_t i, unsigned seed)
{
	return 1 + (uint8_t)(((i * 131) + (i >> 12) * 17 + seed * 61) % 251);
}

static uint8_t model(uint64_t i)
{
	uint8_t v = 0;
	for (int s = 0; s < nsegs; s++)
		if (i >= segs[s].a && i < segs[s].b)
			v = segs[s].seed ? pat(i, segs[s].seed) : 0;
	return v;
}

static void parse_segs(int argc, char **argv)
{
	for (int i = 0; i < argc; i++) {
		unsigned long long a, b; unsigned seed;
		if (sscanf(argv[i], "%llu:%llu:%u", &a, &b, &seed) != 3 || nsegs >= 64) {
			fprintf(stderr, "bad segment %s\n", argv[i]);
			exit(2);
		}
		segs[nsegs++] = (struct seg){ a, b, seed };
	}
}

static int bad;
static void mismatch(const char *what, uint64_t i, int got, int want)
{
	if (bad++ < 6)
		fprintf(stderr, "MISMATCH %s at %llu: got %02x want %02x\n",
			what, (unsigned long long)i, got, want);
}

static sigjmp_buf jb;
static void on_bus(int sig) { (void)sig; siglongjmp(jb, 1); }

static int cmd_check(const char *path, uint64_t total)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0) { perror("open"); return 2; }
	struct stat st;
	if (fstat(fd, &st)) { perror("fstat"); return 2; }
	if ((uint64_t)st.st_size != total) {
		fprintf(stderr, "MISMATCH st_size %lld want %llu\n",
			(long long)st.st_size, (unsigned long long)total);
		return 1;
	}

	// read(2), in chunk sizes that do and do not line up with anything
	static const size_t chunks[] = { 1 << 20, 4096, 777, 65536 + 5 };
	uint8_t *buf = malloc(1 << 20);
	for (unsigned c = 0; c < sizeof chunks / sizeof *chunks; c++) {
		uint64_t off = 0;
		while (off < total) {
			size_t want = chunks[c];
			if (want > total - off) want = total - off;
			ssize_t n = pread(fd, buf, want, off);
			if (n <= 0) {
				fprintf(stderr, "MISMATCH read(%zu) at %llu returned %zd (%s)\n",
					want, (unsigned long long)off, n, n < 0 ? strerror(errno) : "EOF");
				return 1;
			}
			for (ssize_t k = 0; k < n; k++)
				if (buf[k] != model(off + k)) mismatch("read", off + k, buf[k], model(off + k));
			off += n;
		}
		if (pread(fd, buf, 16, total) != 0) mismatch("read at EOF returned data", total, 0, 0);
	}

	// mmap: the file up to the end of its last page
	uint64_t npg = (total + PG - 1) / PG;
	if (npg) {
		uint8_t *m = mmap(NULL, npg * PG, PROT_READ, MAP_SHARED, fd, 0);
		if (m == MAP_FAILED) { perror("mmap"); return 2; }
		for (uint64_t i = 0; i < total; i++)
			if (m[i] != model(i)) mismatch("mmap", i, m[i], model(i));
		for (uint64_t i = total; i < npg * PG; i++)
			if (m[i] != 0) mismatch("mmap past EOF (must be zero)", i, m[i], 0);
		munmap(m, npg * PG);
	}

	// the page after the last one is beyond EOF: SIGBUS
	uint8_t *m2 = mmap(NULL, (npg + 1) * PG, PROT_READ, MAP_SHARED, fd, 0);
	if (m2 != MAP_FAILED) {
		struct sigaction sa = { .sa_handler = on_bus };
		sigaction(SIGBUS, &sa, NULL);
		volatile int bus = 0;
		if (!sigsetjmp(jb, 1)) {
			volatile uint8_t sink = m2[npg * PG];
			(void)sink;
		} else {
			bus = 1;
		}
		if (!bus)
			mismatch("a page wholly beyond EOF did not SIGBUS", npg * PG, 0, 0);
		munmap(m2, (npg + 1) * PG);
	}
	close(fd);
	if (bad) fprintf(stderr, "%d mismatch(es)\n", bad);
	return bad ? 1 : 0;
}

static int cmd_gen(const char *path, uint64_t total)
{
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) { perror("open"); return 2; }
	uint8_t *buf = malloc(total ? total : 1);
	for (uint64_t i = 0; i < total; i++) buf[i] = model(i);
	// one write(2) for the lot: the client's writeback, not this program, decides
	// how it is cut into requests
	uint64_t off = 0;
	while (off < total) {
		ssize_t n = write(fd, buf + off, total - off);
		if (n <= 0) { perror("write"); return 2; }
		off += n;
	}
	if (fsync(fd)) { perror("fsync"); return 2; }
	close(fd);
	return 0;
}

static int cmd_mwrite(const char *path, uint64_t a, uint64_t b, unsigned seed)
{
	int fd = open(path, O_RDWR);
	if (fd < 0) { perror("open"); return 2; }
	struct stat st;
	if (fstat(fd, &st)) { perror("fstat"); return 2; }
	uint64_t size = st.st_size, npg = (size + PG - 1) / PG;
	if (b > size || a > b || !npg) { fprintf(stderr, "range outside the file\n"); return 2; }
	uint8_t *m = mmap(NULL, npg * PG, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (m == MAP_FAILED) { perror("mmap"); return 2; }
	for (uint64_t i = a; i < b; i++) m[i] = pat(i, seed);
	for (uint64_t i = size; i < npg * PG; i++) m[i] = 0xEE;
	if (msync(m, npg * PG, MS_SYNC)) { perror("msync"); return 2; }
	munmap(m, npg * PG);
	close(fd);
	return 0;
}

int main(int argc, char **argv)
{
	if (argc < 3) goto usage;
	if (!strcmp(argv[1], "gen") && argc >= 4) {
		parse_segs(argc - 4, argv + 4);
		return cmd_gen(argv[2], strtoull(argv[3], 0, 0));
	}
	if (!strcmp(argv[1], "check") && argc >= 4) {
		parse_segs(argc - 4, argv + 4);
		return cmd_check(argv[2], strtoull(argv[3], 0, 0));
	}
	if (!strcmp(argv[1], "mwrite") && argc == 6)
		return cmd_mwrite(argv[2], strtoull(argv[3], 0, 0), strtoull(argv[4], 0, 0),
				  strtoul(argv[5], 0, 0));
	if (!strcmp(argv[1], "trunc") && argc == 4) {
		if (truncate(argv[2], strtoull(argv[3], 0, 0))) { perror("truncate"); return 2; }
		return 0;
	}
usage:
	fprintf(stderr, "usage: see the header of mmaptail.c\n");
	return 2;
}
