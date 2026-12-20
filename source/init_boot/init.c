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

/* userdata partition (Linux /home); must match build.sh HOME_PARTUUID. */
#define HOME_PARTUUID "2ecf7789-537d-16df-f8f0-dbba2d080798"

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

/* ------------------------------------------------------------------ */
/* Early USB composite gadget (CDC ACM serial + RNDIS network).        */
/* Created before the rootfs is mounted so the host gets a COM port    */
/* and a network adapter as soon as PID 1 runs; init also echoes its   */
/* progress to /dev/ttyGS0 so the host can see where boot stopped.     */
/* ------------------------------------------------------------------ */

static int usb_tty = -1;

static void usb_log(const char *fmt, ...)
{
	char buf[400];
	char out[440];
	va_list ap;
	int n;

	if (usb_tty < 0)
		return;
	va_start(ap, fmt);
	n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n < 0)
		return;
	if (n > (int)sizeof(buf) - 1)
		n = (int)sizeof(buf) - 1;
	n = snprintf(out, sizeof(out), "meizu-init: %.*s\r\n", n, buf);
	if (n > 0)
		(void)write(usb_tty, out, (size_t)n);
}

static int mkdir_p(const char *path)
{
	char buf[256];
	size_t i;

	snprintf(buf, sizeof(buf), "%s", path);
	for (i = 1; buf[i]; i++) {
		if (buf[i] != '/')
			continue;
		buf[i] = '\0';
		(void)mkdir(buf, 0755);
		buf[i] = '/';
	}
	return mkdir(buf, 0755);
}

static int cfg_write(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	int ret;

	if (fd < 0)
		return -1;
	ret = write(fd, val, strlen(val)) == (ssize_t)strlen(val) ? 0 : -1;
	close(fd);
	return ret;
}

static void cfg_link(const char *g, const char *target, const char *linkrel)
{
	char t[256];
	char l[256];

	snprintf(t, sizeof(t), "%s/%s", g, target);
	snprintf(l, sizeof(l), "%s/%s", g, linkrel);
	if (symlink(t, l) != 0)
		klog("early gadget: symlink %s -> %s failed errno=%d",
		     l, t, errno);
}

static void early_usb_gadget(void)
{
	const char *g = "/sys/kernel/config/usb_gadget/g1";
	char udc[128] = "";
	char p[256];
	DIR *d;
	struct dirent *de;
	int i, fd;

	/* If built-in kernel g_serial already created ttyGS0, reuse it and do
	 * not fight it for the UDC with a second configfs gadget. */
	{
		int tfd = open("/dev/ttyGS0", O_WRONLY | O_NOCTTY | O_CLOEXEC);
		if (tfd >= 0) {
			usb_tty = tfd;
			klog("early gadget: reusing kernel ttyGS0");
			usb_log("kernel g_serial ttyGS0 ready");
			return;
		}
	}

	mkdir("/sys/kernel/config", 0755);
	if (mount("configfs", "/sys/kernel/config", "configfs", 0, NULL) != 0 &&
	    errno != EBUSY) {
		klog("early gadget: configfs mount failed errno=%d", errno);
		return;
	}

	for (i = 0; i < 30 && !udc[0]; i++) {
		d = opendir("/sys/class/udc");
		if (d) {
			while ((de = readdir(d))) {
				if (de->d_name[0] == '.')
					continue;
				snprintf(udc, sizeof(udc), "%s", de->d_name);
				break;
			}
			closedir(d);
		}
		if (!udc[0])
			usleep(100000);
	}
	if (!udc[0]) {
		klog("early gadget: no UDC registered");
		return;
	}
	klog("early gadget: UDC=%s", udc);

	snprintf(p, sizeof(p), "%s", g);
	(void)mkdir_p(p);

#define WR(rel, val) do { \
	snprintf(p, sizeof(p), "%s/%s", g, rel); \
	if (cfg_write(p, val) != 0) \
		klog("early gadget: write %s failed errno=%d", rel, errno); \
} while (0)
#define MKD(rel) do { \
	snprintf(p, sizeof(p), "%s/%s", g, rel); \
	(void)mkdir_p(p); \
} while (0)

	WR("idVendor", "0x1d6b");
	WR("idProduct", "0x0104");
	WR("bcdDevice", "0x0100");
	WR("bcdUSB", "0x0200");

	MKD("strings/0x409");
	WR("strings/0x409/manufacturer", "Meizu");
	WR("strings/0x409/product", "m2381 mainline gadget");
	WR("strings/0x409/serialnumber", "MZ2381000001");

	MKD("configs/c.1/strings/0x409");
	WR("configs/c.1/strings/0x409/configuration", "acm+ncm");
	WR("configs/c.1/MaxPower", "250");

	MKD("functions/acm.GS0");
	MKD("functions/ncm.0");
	WR("functions/ncm.0/host_addr", "02:1a:11:00:00:01");
	WR("functions/ncm.0/dev_addr", "02:1a:11:00:00:02");
	/* u_ether requires exactly one %d in ifname (usb%d -> usb0). */
	WR("functions/ncm.0/ifname", "usb%d");

	cfg_link(g, "functions/acm.GS0", "configs/c.1/acm.GS0");
	cfg_link(g, "functions/ncm.0", "configs/c.1/ncm.0");

	/* Microsoft OS descriptors so Windows binds its inbox RNDIS driver. */
	MKD("os_desc");
	WR("os_desc/use", "1");
	WR("os_desc/b_vendor_code", "0xcd");
	WR("os_desc/qw_sign", "MSFT100");
	cfg_link(g, "configs/c.1", "os_desc/c.1");

	WR("UDC", udc);

	for (i = 0; i < 30 && usb_tty < 0; i++) {
		fd = open("/dev/ttyGS0", O_WRONLY | O_NOCTTY | O_CLOEXEC);
		if (fd >= 0) {
			usb_tty = fd;
			break;
		}
		usleep(100000);
	}
	if (usb_tty < 0)
		klog("early gadget: /dev/ttyGS0 did not appear");
	else
		usb_log("early gadget up: udc=%s", udc);
#undef WR
#undef MKD
}


/* ------------------------------------------------------------------ */
/* Repair ext4 inode 8 (journal) extent-tree block checksum.          */
/*                                                                    */
/* The device's fastboot sparse writer can leave the tail checksum of */
/* the journal inode's extent leaf block stale (observed: on-disk     */
/* 0xb854df67 vs flashed 0x2dd1dfd5), after which the kernel rejects  */
/* the journal inode (ext4_find_extent -> bad header/extent, jbd2     */
/* Cannot locate journal superblock) and mount() fails with EINVAL.   */
/* Recompute the crc32c tail exactly like the kernel does and write   */
/* it back before mounting.                                           */
/* ------------------------------------------------------------------ */
static uint32_t crc32c_tbl[256];

static void crc32c_init(void)
{
	uint32_t i, c, k;

	for (i = 0; i < 256; i++) {
		c = i;
		for (k = 0; k < 8; k++)
			c = (c >> 1) ^ (0x82f63b78u & (0u - (c & 1u)));
		crc32c_tbl[i] = c;
	}
}

static uint32_t crc32c_le(uint32_t crc, const unsigned char *p, size_t n)
{
	while (n--)
		crc = crc32c_tbl[(crc ^ *p++) & 0xff] ^ (crc >> 8);
	return crc;
}

static int fix_ext4_journal_extent(const char *dev)
{
	unsigned char sb[1024], gd[64], ino[512];
	unsigned char *blk = NULL;
	uint32_t bs, inode_size, desc_size, incompat, ro_compat, gen, seed;
	uint64_t itable, leaf;
	ssize_t n;
	int fd, depth, i, ret = -1;

	fd = open(dev, O_RDWR | O_CLOEXEC);
	if (fd < 0) {
		klog("ext4 fix: open %s errno=%d", dev, errno);
		return -1;
	}
	n = pread(fd, sb, sizeof(sb), 1024);
	if (n != (ssize_t)sizeof(sb) || sb[0x38] != 0x53 || sb[0x39] != 0xef) {
		klog("ext4 fix: no ext4 superblock");
		goto out;
	}
	bs = 1024u << le32(sb + 0x18);
	if (bs < 1024 || bs > 65536) {
		klog("ext4 fix: bad block size %u", bs);
		goto out;
	}
	inode_size = (uint32_t)sb[0x58] | ((uint32_t)sb[0x59] << 8);
	if (inode_size < 128 || inode_size > sizeof(ino)) {
		klog("ext4 fix: bad inode size %u", inode_size);
		goto out;
	}
	desc_size = (uint32_t)sb[0xfe] | ((uint32_t)sb[0xff] << 8);
	if (desc_size < 32)
		desc_size = 32;
	if (desc_size > sizeof(gd))
		desc_size = sizeof(gd);
	ro_compat = le32(sb + 0x64);
	incompat = le32(sb + 0x60);
	if (!(ro_compat & 0x400)) {
		klog("ext4 fix: metadata_csum not enabled, nothing to repair");
		ret = 0;
		goto out;
	}
	if (n != (ssize_t)sizeof(sb) || pread(fd, gd, desc_size, bs) != (ssize_t)desc_size) {
		klog("ext4 fix: cannot read group descriptor");
		goto out;
	}
	itable = le32(gd + 8);
	if (desc_size >= 64 && (incompat & 0x80))
		itable |= (uint64_t)le32(gd + 0x28) << 32;
	if (pread(fd, ino, inode_size, (off_t)(itable * bs + 7 * inode_size)) != (ssize_t)inode_size) {
		klog("ext4 fix: cannot read inode 8");
		goto out;
	}
	if ((le32(ino + 40) & 0xffff) != 0xf30a) {
		klog("ext4 fix: inode 8 is not extent based");
		goto out;
	}
	depth = (int)((uint32_t)ino[46] | ((uint32_t)ino[47] << 8));
	if (depth <= 0) {
		klog("ext4 fix: inode 8 extent depth=%d (inline, no leaf csum)", depth);
		ret = 0;
		goto out;
	}
	/* First index entry starts at offset 52: ei_block(4), leaf_lo(4), leaf_hi(2). */
	leaf = le32(ino + 56);
	if (depth == 1) {
		leaf |= (uint64_t)((uint32_t)ino[60] | ((uint32_t)ino[61] << 8)) << 32;
	} else {
		klog("ext4 fix: inode 8 depth=%d, only depth 1 handled", depth);
		goto out;
	}
	gen = le32(ino + 0x64);
	if (incompat & 0x2000)
		seed = le32(sb + 0x270);
	else
		seed = crc32c_le(0xffffffffu, sb + 0x68, 16);
	seed = crc32c_le(seed, (const unsigned char *)&(uint32_t){ 8 }, 4);
	seed = crc32c_le(seed, (const unsigned char *)&gen, 4);

	blk = malloc(bs);
	if (!blk)
		goto out;
	if (pread(fd, blk, bs, (off_t)(leaf * bs)) != (ssize_t)bs) {
		klog("ext4 fix: cannot read leaf block %llu", (unsigned long long)leaf);
		goto out;
	}
	if ((le32(blk) & 0xffff) != 0xf30a) {
		klog("ext4 fix: leaf %llu bad magic", (unsigned long long)leaf);
		goto out;
	}
	{
		uint32_t stored = le32(blk + bs - 4);
		uint32_t calc = crc32c_le(seed, blk, bs - 4);

		if (stored == calc) {
			klog("ext4 fix: inode 8 leaf csum ok (%#x)", stored);
			ret = 0;
			goto out;
		}
		klog("ext4 fix: inode 8 leaf stored=%#x calc=%#x -> patching", stored, calc);
		blk[bs - 4] = (unsigned char)(calc & 0xff);
		blk[bs - 3] = (unsigned char)((calc >> 8) & 0xff);
		blk[bs - 2] = (unsigned char)((calc >> 16) & 0xff);
		blk[bs - 1] = (unsigned char)((calc >> 24) & 0xff);
		for (i = 0; i < 3; i++) {
			if (pwrite(fd, blk, bs, (off_t)(leaf * bs)) == (ssize_t)bs) {
				fsync(fd);
				break;
			}
			usleep(50000);
		}
		if (i == 3) {
			klog("ext4 fix: write failed errno=%d", errno);
			goto out;
		}
		if (pread(fd, blk, bs, (off_t)(leaf * bs)) == (ssize_t)bs) {
			uint32_t now = le32(blk + bs - 4);

			klog("ext4 fix: verify now=%#x expect=%#x %s", now, calc,
			     now == calc ? "OK" : "FAIL");
			ret = (now == calc) ? 0 : -1;
		}
	}
out:
	free(blk);
	close(fd);
	return ret;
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
	early_usb_gadget();
	usb_log("PID1 started");
	if (parse_root(root, sizeof(root)) != 0) {
		klog("no root= on kernel command line");
		usb_log("FATAL: no root= on kernel command line");
		idle_forever();
	}
	klog("kernel root=%s", root);
	usb_log("kernel root=%s", root);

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
		usb_log("FATAL: root device %s not found", root);
		idle_forever();
	}
	klog("resolved root device=%s", dev);
	crc32c_init();
	fix_ext4_journal_extent(dev);
	{
		char hdev[128];

		if (find_by_partuuid(HOME_PARTUUID, hdev, sizeof(hdev))) {
			klog("resolved home device=%s", hdev);
			fix_ext4_journal_extent(hdev);
		} else {
			klog("home partition %s not found", HOME_PARTUUID);
		}
	}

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
		usb_log("FATAL: mount %s failed errno=%d", dev, errno);
		idle_forever();
	}
	klog("mounted %s on /mnt", dev);
	usb_log("mounted root %s", dev);

	key = stat("/mnt/sbin/init", &st) == 0 ? "/sbin/init" :
	      (stat("/mnt/usr/lib/systemd/systemd", &st) == 0 ?
	       "/usr/lib/systemd/systemd" : NULL);
	if (!key) {
		klog("no init found on root filesystem");
		usb_log("FATAL: no init (systemd) on rootfs");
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
		usb_log("FATAL: chroot failed errno=%d", errno);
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
		usb_log("exec %s", key);
		execve(key, argv, envp);
	}
	klog("exec failed errno=%d", errno);
	usb_log("FATAL: exec failed errno=%d", errno);
	idle_forever();
	return 0;
}
