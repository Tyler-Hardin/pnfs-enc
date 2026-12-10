// SPDX-License-Identifier: GPL-2.0
/*
 * Write a file with write(2) and then keep it open, doing nothing, until killed.
 *
 *   holdwrite <path> <bytes>
 *
 * Writes <bytes> of zeros, prints "written", and waits. The point is what it does
 * NOT do: close. On NFS a close(2) flushes the file synchronously (nfs_file_flush ->
 * nfs_wb_all, WB_SYNC_ALL), and a synchronous flush asks for a FILE_SYNC write of
 * whatever the background flusher had not got to yet. So a test of "background
 * writeback is unstable" that writes with dd - which closes on exit - is a race
 * between dd's exit and the flusher, and under load dd wins. Here only the flusher
 * writes; the test kills this process when it has asserted what it wanted.
 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	if (argc != 3) {
		fprintf(stderr, "usage: %s <path> <bytes>\n", argv[0]);
		return 2;
	}
	unsigned long left = strtoul(argv[2], NULL, 0);
	int fd = open(argv[1], O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) { perror("open"); return 2; }

	static char buf[1 << 20];
	while (left) {
		size_t n = left < sizeof buf ? left : sizeof buf;
		ssize_t w = write(fd, buf, n);
		if (w <= 0) { perror("write"); return 1; }
		left -= w;
	}
	printf("written\n");
	fflush(stdout);
	for (;;)
		pause();
}
