// SPDX-License-Identifier: GPL-2.0
/*
 * Meizu 20 (m2381) power key policy.
 *
 * Short press: blank VT + backlight off, then enter s2idle suspend
 *              ("freeze" with /sys/power/mem_sleep=s2idle).  Resume happens
 *              through the PMIC pwrkey wakeup IRQ or the Goodix touch
 *              controller wake gesture IRQ; on resume the VT and backlight
 *              are restored.
 * Long press:  power off (systemctl poweroff --no-block).
 *
 * SIGUSR1 is a headless test hook for the short-press path (screen off +
 * s2idle suspend); it is used by the bring-up verification scripts.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <linux/input.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifndef TIOCLINUX
#define TIOCLINUX 0x541c
#endif
#define TIOCL_UNBLANKSCREEN 4
#define TIOCL_BLANKSCREEN 14

#define LONG_PRESS_MS 2500

static int vt_fd = -1;
static char bl_path[256];
static int bl_saved = -1;
static int screen_off;
static volatile sig_atomic_t sig_toggle;

static void on_sigusr1(int sig)
{
	(void)sig;
	sig_toggle = 1;
}

static long long now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int read_int(const char *path)
{
	FILE *f = fopen(path, "r");
	int v = -1;

	if (!f)
		return -1;
	if (fscanf(f, "%d", &v) != 1)
		v = -1;
	fclose(f);
	return v;
}

static int write_str(const char *path, const char *s)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	ssize_t n;

	if (fd < 0)
		return -errno;
	n = write(fd, s, strlen(s));
	close(fd);
	return n == (ssize_t)strlen(s) ? 0 : -EIO;
}

static int set_brightness(int v)
{
	char buf[16];

	snprintf(buf, sizeof(buf), "%d", v);
	return write_str(bl_path, buf);
}

static void ensure_wakeup(const char *pattern)
{
	glob_t g;
	size_t i;

	if (glob(pattern, 0, NULL, &g) != 0)
		return;
	for (i = 0; i < g.gl_pathc; i++) {
		int v = read_int(g.gl_pathv[i]);

		if (v == 1)
			continue;
		if (write_str(g.gl_pathv[i], "enabled") == 0)
			fprintf(stderr, "powerkey: enabled wakeup %s\n",
				g.gl_pathv[i]);
	}
	globfree(&g);
}

static int vt_blank(int blank)
{
	unsigned char c = blank ? TIOCL_BLANKSCREEN : TIOCL_UNBLANKSCREEN;

	if (vt_fd < 0)
		return -1;
	return ioctl(vt_fd, TIOCLINUX, &c);
}

static int find_backlight(void)
{
	DIR *d = opendir("/sys/class/backlight");
	struct dirent *de;

	bl_path[0] = '\0';
	if (!d)
		return -1;
	while ((de = readdir(d))) {
		if (de->d_name[0] == '.')
			continue;
		snprintf(bl_path, sizeof(bl_path),
			 "/sys/class/backlight/%s/brightness", de->d_name);
		break;
	}
	closedir(d);
	return bl_path[0] ? 0 : -1;
}

/* The panel/backlight and tty0 may probe after the service starts; resolve
 * them lazily so the first short press still blanks and restores correctly. */
static void ensure_display(void)
{
	if (bl_path[0] == '\0' && find_backlight() == 0)
		fprintf(stderr, "powerkey: backlight resolved at %s\n", bl_path);
	if (vt_fd < 0)
		vt_fd = open("/dev/tty0", O_RDWR | O_CLOEXEC);
}

static void screen_off_enter(void)
{
	if (screen_off)
		return;
	ensure_display();
	bl_saved = read_int(bl_path);
	vt_blank(1);
	if (bl_saved > 0)
		set_brightness(0);
	screen_off = 1;
	fprintf(stderr, "powerkey: screen off (saved_bl=%d, bl_now=%d)\n",
		bl_saved, read_int(bl_path));
}

static void screen_on_restore(void)
{
	int bl;

	if (!screen_off)
		return;
	ensure_display();
	vt_blank(0);
	if (bl_saved > 0)
		set_brightness(bl_saved);
	bl = read_int(bl_path);
	screen_off = 0;
	fprintf(stderr, "powerkey: screen on (restored_bl=%d, bl_now=%d)\n",
		bl_saved, bl);
}

static void drain_input(int fd)
{
	struct input_event ev[32];

	while (read(fd, ev, sizeof(ev)) > 0)
		;
}

/*
 * Deep PSCI CPU idle states (power collapse / cluster power down) drop the
 * wakeup path for SPMI/PMIC interrupts on this platform: an RTC alarm set
 * while the CPU is in state1 never wakes the system and the machine hard
 * resets ~40s later.  While suspended, keep every CPU in WFI (state0, GIC
 * stays live) so the RTC alarm, pwrkey and touch wakeups are all delivered.
 * The previous settings are restored right after resume so runtime CPU idle
 * keeps using power collapse.
 *
 * sysfs paths look like /sys/devices/system/cpu/cpuN/cpuidle/stateM/disable
 */
static char idle_saved_path[64][128];
static int idle_saved_cnt;

static void idle_deep_disable(void)
{
	glob_t g;
	size_t i;

	idle_saved_cnt = 0;
	if (glob("/sys/devices/system/cpu/cpu*/cpuidle/state*/disable",
		 0, NULL, &g) != 0) {
		fprintf(stderr, "powerkey: no cpuidle disable nodes\n");
		return;
	}
	for (i = 0; i < g.gl_pathc &&
	     idle_saved_cnt < (int)(sizeof(idle_saved_path) / sizeof(idle_saved_path[0]));
	     i++) {
		const char *p = strstr(g.gl_pathv[i], "/cpuidle/state");
		int st = p ? atoi(p + strlen("/cpuidle/state")) : 0;

		if (st == 0)
			continue; /* keep WFI */
		if (read_int(g.gl_pathv[i]) != 0)
			continue; /* already disabled */
		if (write_str(g.gl_pathv[i], "1") != 0)
			continue;
		snprintf(idle_saved_path[idle_saved_cnt],
			 sizeof(idle_saved_path[0]), "%s", g.gl_pathv[i]);
		idle_saved_cnt++;
	}
	globfree(&g);
	fprintf(stderr, "powerkey: disabled %d deep cpuidle states for suspend\n",
		idle_saved_cnt);
}

static void idle_deep_restore(void)
{
	int i;

	for (i = 0; i < idle_saved_cnt; i++)
		write_str(idle_saved_path[i], "0");
	if (idle_saved_cnt)
		fprintf(stderr, "powerkey: restored %d deep cpuidle states\n",
			idle_saved_cnt);
	idle_saved_cnt = 0;
}

static void do_suspend(int evfd)
{
	int stfd;
	ssize_t n;

	screen_off_enter();
	/* Keep the PMIC pwrkey and Goodix touch IRQs as wake sources. */
	ensure_wakeup("/sys/devices/platform/soc@0/*.spmi/spmi-0/0-00/*:pon@1300/*:pwrkey/power/wakeup");
	ensure_wakeup("/sys/bus/i2c/devices/*/power/wakeup");
	write_str("/sys/power/mem_sleep", "s2idle");
	/* Keep CPUs in WFI during s2idle so PMIC/RTC wakeups reach the GIC. */
	idle_deep_disable();

	fprintf(stderr, "powerkey: entering s2idle suspend\n");
	fflush(stderr);
	stfd = open("/sys/power/state", O_WRONLY | O_CLOEXEC);
	if (stfd < 0) {
		fprintf(stderr, "powerkey: open /sys/power/state: %s\n",
			strerror(errno));
		idle_deep_restore();
		screen_on_restore();
		return;
	}
	n = write(stfd, "freeze", 6);
	if (n < 0)
		fprintf(stderr, "powerkey: suspend write: %s\n",
			strerror(errno));
	close(stfd);

	fprintf(stderr, "powerkey: resumed from s2idle suspend\n");
	idle_deep_restore();
	screen_on_restore();
	/* Discard the wake key press (and any queued events). */
	drain_input(evfd);
	fflush(stderr);
}

static int find_pwrkey(int *outfd)
{
	int i;

	for (i = 0; i < 32; i++) {
		char namepath[128], devpath[64];
		FILE *f;
		char line[128] = {};

		snprintf(namepath, sizeof(namepath),
			 "/sys/class/input/event%d/device/name", i);
		f = fopen(namepath, "r");
		if (!f)
			continue;
		if (!fgets(line, sizeof(line), f)) {
			fclose(f);
			continue;
		}
		fclose(f);
		if (!strstr(line, "pmic_pwrkey"))
			continue;
		snprintf(devpath, sizeof(devpath), "/dev/input/event%d", i);
		*outfd = open(devpath, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		if (*outfd < 0)
			return -1;
		fprintf(stderr, "powerkey: using %s\n", devpath);
		return 0;
	}
	return -1;
}

int main(void)
{
	struct sigaction sa;
	int evfd = -1, pressed = 0, long_fired = 0;
	long long press_t = 0;

	setvbuf(stderr, NULL, _IONBF, 0);

	if (find_backlight() == 0)
		vt_fd = open("/dev/tty0", O_RDWR | O_CLOEXEC);
	else
		fprintf(stderr, "powerkey: no backlight found\n");

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_sigusr1;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGUSR1, &sa, NULL);

	if (find_pwrkey(&evfd) < 0) {
		fprintf(stderr, "powerkey: pmic_pwrkey input not found\n");
		return 1;
	}

	ensure_wakeup("/sys/devices/platform/soc@0/*.spmi/spmi-0/0-00/*:pon@1300/*:pwrkey/power/wakeup");
	ensure_wakeup("/sys/bus/i2c/devices/*/power/wakeup");
	write_str("/sys/power/mem_sleep", "s2idle");

	fprintf(stderr, "powerkey: policy started (backlight=%d, vt_fd=%d, mem_sleep=s2idle)\n",
		read_int(bl_path), vt_fd);

	for (;;) {
		fd_set rfds;
		struct timeval tv = { .tv_sec = 0, .tv_usec = 100000 };
		int r;

		if (sig_toggle) {
			sig_toggle = 0;
			pressed = 0;
			do_suspend(evfd);
			continue;
		}

		FD_ZERO(&rfds);
		FD_SET(evfd, &rfds);
		r = select(evfd + 1, &rfds, NULL, NULL, &tv);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			fprintf(stderr, "powerkey: select: %s\n", strerror(errno));
			usleep(100000);
			continue;
		}
		if (r == 0) {
			if (pressed && !long_fired &&
			    now_ms() - press_t >= LONG_PRESS_MS) {
				long_fired = 1;
				fprintf(stderr, "powerkey: long press -> poweroff\n");
				if (system("/usr/bin/systemctl poweroff --no-block") != 0)
					fprintf(stderr, "powerkey: systemctl poweroff failed\n");
			}
			continue;
		}
		if (FD_ISSET(evfd, &rfds)) {
			struct input_event ev[32];
			ssize_t n = read(evfd, ev, sizeof(ev));
			ssize_t i;

			if (n <= 0)
				continue;
			for (i = 0; i < n / (ssize_t)sizeof(ev[0]); i++) {
				if (ev[i].type != EV_KEY || ev[i].code != KEY_POWER)
					continue;
				if (ev[i].value == 1) {
					pressed = 1;
					long_fired = 0;
					press_t = now_ms();
				} else if (ev[i].value == 0 && pressed) {
					long long held = now_ms() - press_t;

					pressed = 0;
					if (!long_fired && held < LONG_PRESS_MS)
						do_suspend(evfd);
				}
			}
		}
	}
	return 0;
}
