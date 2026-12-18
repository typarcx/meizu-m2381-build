/*
 * Minimal initramfs init for Meizu 20 (m2381 / kalama) mainline Linux.
 *
 * Runs from init_boot (Android boot header v4 generic ramdisk).  It follows
 * the standard initramfs contract: mount early pseudo filesystems, honor the
 * kernel command line root= parameter (provided by vendor_boot cmdline and
 * bootconfig), mount the root filesystem, then switch_root into the real
 * userspace init (/sbin/init or /usr/lib/systemd/systemd).
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

static int log_fd = -1;

static void klog(const char *fmt, ...)
{
	char buf[512];
	char out[600];
	va_list ap;
	int n;

	va_start(ap, fmt);
	n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n < 0)
		return;
	if (n > (int)sizeof(buf) - 1)
		n = (int)sizeof(buf) - 1;
	n = snprintf(out, sizeof(out), "meizu-init: %.*s\n", n, buf);
	if (n > 0) {
		if (log_fd >= 0)
			(void)write(log_fd, out, (size_t)n);
		(void)write(STDOUT_FILENO, out, (size_t)n);
	}
}

static void idle_forever(void)
{
	for (;;)
		pause();
}

static uint32_t le32(const unsigned char *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
	       ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t le16(const unsigned char *p)
{
	return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint64_t le64(const unsigned char *p)
{
	return (uint64_t)le32(p) | ((uint64_t)le32(p + 4) << 32);
}

static int guid_to_str(const unsigned char *g, char *out, size_t outsz)
{
	return snprintf(out, outsz,
		"%08x-%04x-%04x-%02x%02x-%02x%02x%02x%02x%02x%02x",
		le32(g), le16(g + 4), le16(g + 6),
		g[8], g[9], g[10], g[11], g[12], g[13], g[14], g[15]);
}

static int is_whole_sd(const char *name)
{
	const char *p = name;
	int letters = 0;

	if (name[0] != 's' || name[1] != 'd')
		return 0;
	p = name + 2;
	while (*p >= 'a' && *p <= 'z') {
		letters++;
		p++;
	}
	return letters >= 1 && *p == '\0';
}

/*
 * Find the partition whose GPT unique GUID equals want (canonical lowercase
 * string) and return "/dev/sdXN".
 */
static int find_by_partuuid(const char *want, char *out, size_t outsz)
{
	DIR *d = opendir("/dev");
	struct dirent *de;
	int found = 0;

	if (!d)
		return 0;
	while (!found && (de = readdir(d))) {
		char disk[96];
		char path[128];
		unsigned char hdr[8192];
		int fd;
		ssize_t n;
		int ss;

		if (!is_whole_sd(de->d_name))
			continue;
		snprintf(disk, sizeof(disk), "%s", de->d_name);
		snprintf(path, sizeof(path), "/dev/%s", disk);
		fd = open(path, O_RDONLY);
		if (fd < 0)
			continue;
		n = pread(fd, hdr, sizeof(hdr), 0);
		if (n < 1024) {
			close(fd);
			continue;
		}
		for (ss = 512; ss <= 4096; ss <<= 3) {
			const unsigned char *h;
			uint64_t entry_lba;
			uint32_t num, esz, i;
			unsigned char *tbl;
			size_t tblsz;

			if ((ss == 512 && n < 1024) || (ss == 4096 && n < 4096 + 512))
				continue;
			h = hdr + ss;
			if (memcmp(h, "EFI PART", 8) != 0)
				continue;
			entry_lba = le64(h + 72);
			num = le32(h + 80);
			esz = le32(h + 84);
			if (esz < 128 || esz > 512 || num == 0 || num > 512)
				continue;
			tblsz = (size_t)num * esz;
			tbl = malloc(tblsz);
			if (!tbl)
				continue;
			if (pread(fd, tbl, tblsz, (off_t)(entry_lba * (uint64_t)ss)) !=
			    (ssize_t)tblsz) {
				free(tbl);
				continue;
			}
			for (i = 0; i < num; i++) {
				const unsigned char *e = tbl + (size_t)i * esz;
				char gs[40];

				/* skip empty entries (type GUID all zero) */
				int z = 1, k;
				for (k = 0; k < 16; k++)
					if (e[k] != 0) {
						z = 0;
						break;
					}
				if (z)
					continue;
				guid_to_str(e + 16, gs, sizeof(gs));
				if (strcasecmp(gs, want) == 0) {
					snprintf(out, outsz, "/dev/%s%u", disk, i + 1);
					found = 1;
					break;
				}
			}
			free(tbl);
			if (found)
				break;
		}
		close(fd);
	}
	closedir(d);
	return found;
}

static int find_by_fsuuid(const char *want, char *out, size_t outsz)
{
	DIR *d = opendir("/dev");
	struct dirent *de;
	int found = 0;

	if (!d)
		return 0;
	while (!found && (de = readdir(d))) {
		char path[128];
		unsigned char sb[2048];
		int fd;
		ssize_t n;
		char u[40];

		if (strncmp(de->d_name, "sd", 2) != 0)
			continue;
		snprintf(path, sizeof(path), "/dev/%s", de->d_name);
		fd = open(path, O_RDONLY);
		if (fd < 0)
			continue;
		n = pread(fd, sb, sizeof(sb), 0);
		close(fd);
		if (n < 0x478 || sb[0x438] != 0x53 || sb[0x439] != 0xEF)
			continue;
		snprintf(u, sizeof(u),
			"%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
			sb[0x468], sb[0x469], sb[0x46a], sb[0x46b],
			sb[0x46c], sb[0x46d], sb[0x46e], sb[0x46f],
			sb[0x470], sb[0x471], sb[0x472], sb[0x473],
			sb[0x474], sb[0x475], sb[0x476], sb[0x477]);
		if (strcasecmp(u, want) == 0) {
			snprintf(out, outsz, "%s", path);
			found = 1;
		}
	}
	closedir(d);
	return found;
}

/* Return the last root=<value> token from /proc/cmdline. */
static int parse_root(char *out, size_t outsz)
{
	char buf[4096];
	char *p, *last = NULL;
	int fd;
	ssize_t n;

	fd = open("/proc/cmdline", O_RDONLY);
	if (fd < 0)
		return -1;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return -1;
	buf[n] = '\0';
	p = buf;
	while ((p = strstr(p, "root=")) != NULL) {
		if (p == buf || p[-1] == ' ' || p[-1] == '\t')
			last = p + 5;
		p += 5;
	}
	if (!last)
		return -1;
	p = last;
	while (*p && *p != ' ' && *p != '\t' && *p != '\n')
		p++;
	*p = '\0';
	if ((last[0] == '"' || last[0] == '\'') && p > last + 1) {
		last++;
		if (*(p - 1) == '"' || *(p - 1) == '\'')
			*(p - 1) = '\0';
	}
	if (*last == '\0')
		return -1;
	snprintf(out, outsz, "%s", last);
	return 0;
}

int main(void)
{
	char root[512];
	char dev[128];
	const char *key;
	int i, fd;
	struct stat st;

	mkdir("/proc", 0755);
	mkdir("/sys", 0755);
	mkdir("/dev", 0755);
	mkdir("/mnt", 0755);
	mkdir("/tmp", 1777);
	mount("proc", "/proc", "proc", 0, NULL);
	mount("sysfs", "/sys", "sysfs", 0, NULL);
	mount("devtmpfs", "/dev", "devtmpfs", 0, "mode=0755");

	fd = open("/dev/kmsg", O_WRONLY | O_CLOEXEC);
	if (fd >= 0)
		log_fd = fd;

	klog("start pid=%d", getpid());
	if (parse_root(root, sizeof(root)) != 0) {
		klog("no root= on kernel command line");
		idle_forever();
	}
	klog("kernel root=%s", root);

	for (i = 0; i < 100; i++) {
		if (strncmp(root, "PARTUUID=", 9) == 0 &&
		    find_by_partuuid(root + 9, dev, sizeof(dev)))
			break;
		if (strncmp(root, "UUID=", 5) == 0 &&
		    find_by_fsuuid(root + 5, dev, sizeof(dev)))
			break;
		if (root[0] == '/' && stat(root, &st) == 0 &&
		    S_ISBLK(st.st_mode)) {
			snprintf(dev, sizeof(dev), "%s", root);
			break;
		}
		usleep(150000);
	}
	if (i >= 100) {
		klog("root device for %s not found after wait", root);
		idle_forever();
	}
	klog("resolved root device=%s", dev);

	for (i = 0; i < 100; i++) {
		errno = 0;
		if (mount(dev, "/mnt", "ext4", 0, "rw") == 0)
			break;
		if (errno != EBUSY && errno != ENODEV && errno != EAGAIN)
			klog("mount %s attempt %d errno=%d", dev, i, errno);
		usleep(100000);
	}
	if (i >= 100) {
		klog("failed to mount %s", dev);
		idle_forever();
	}
	klog("mounted %s on /mnt", dev);

	key = stat("/mnt/sbin/init", &st) == 0 ? "/sbin/init" :
	      (stat("/mnt/usr/lib/systemd/systemd", &st) == 0 ?
	       "/usr/lib/systemd/systemd" : NULL);
	if (!key) {
		klog("no init found on root filesystem");
		idle_forever();
	}

	mkdir("/mnt/proc", 0755);
	mkdir("/mnt/sys", 0755);
	mkdir("/mnt/dev", 0755);
	mount("/proc", "/mnt/proc", NULL, MS_MOVE, NULL);
	mount("/sys", "/mnt/sys", NULL, MS_MOVE, NULL);
	mount("/dev", "/mnt/dev", NULL, MS_MOVE, NULL);
	if (chdir("/mnt") != 0 || chroot(".") != 0) {
		klog("chroot failed errno=%d", errno);
		idle_forever();
	}
	{
		char *argv[] = { (char *)key, NULL };
		char *envp[] = {
			"HOME=/", "TERM=linux",
			"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
			NULL
		};
		chdir("/");
		klog("exec %s", key);
		execve(key, argv, envp);
	}
	klog("exec failed errno=%d", errno);
	idle_forever();
	return 0;
}
