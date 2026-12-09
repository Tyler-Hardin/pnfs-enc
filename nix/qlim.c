/*
 * Set and read a user's space quota on a mounted filesystem, by fd.
 *
 *   qlim set <mountpoint> <uid> <hard-KiB>   hard limit, 0 for none
 *   qlim get <mountpoint> <uid>              "used=<bytes> hard=<KiB>"
 *
 * The quota-tools commands pick a quota *format* from the filesystem type, and
 * bcachefs is not one they know; this goes straight to quotactl_fd(2) with the
 * VFS commands, which is what bcachefs implements, and so does not depend on
 * what a tool guesses. An fd on the filesystem is all it takes - no block
 * device to name, which for a multi-device filesystem is not even a well
 * defined thing.
 *
 * What it is for: nix/tests/encoded-limits.nix, which needs to put a hard
 * limit on a user and then ask how much of it a file written through the data
 * service has used.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/quota.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef SYS_quotactl_fd
#define SYS_quotactl_fd 443	/* the same number on every architecture */
#endif

static int quotactl_fd(int fd, int cmd, unsigned id, void *addr)
{
	return syscall(SYS_quotactl_fd, fd, cmd, id, addr);
}

int main(int argc, char **argv)
{
	struct dqblk dq;
	unsigned long uid;
	int fd, ret;

	if (argc < 4 || (strcmp(argv[1], "set") && strcmp(argv[1], "get")) ||
	    (!strcmp(argv[1], "set") && argc != 5)) {
		fprintf(stderr, "usage: qlim set <mnt> <uid> <hard-KiB> | qlim get <mnt> <uid>\n");
		return 2;
	}

	uid = strtoul(argv[3], NULL, 10);
	fd = open(argv[2], O_RDONLY | O_DIRECTORY);
	if (fd < 0) {
		perror(argv[2]);
		return 1;
	}

	memset(&dq, 0, sizeof(dq));

	if (!strcmp(argv[1], "set")) {
		dq.dqb_bhardlimit = strtoull(argv[4], NULL, 10);
		dq.dqb_valid = QIF_BLIMITS;
		ret = quotactl_fd(fd, QCMD(Q_SETQUOTA, USRQUOTA), uid, &dq);
		if (ret) {
			fprintf(stderr, "Q_SETQUOTA: %s\n", strerror(errno));
			return 1;
		}
		return 0;
	}

	ret = quotactl_fd(fd, QCMD(Q_GETQUOTA, USRQUOTA), uid, &dq);
	if (ret) {
		fprintf(stderr, "Q_GETQUOTA: %s\n", strerror(errno));
		return 1;
	}
	printf("used=%llu hard=%llu\n",
	       (unsigned long long) dq.dqb_curspace,
	       (unsigned long long) dq.dqb_bhardlimit);
	return 0;
}
