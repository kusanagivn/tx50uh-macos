#define __STDC_WANT_LIB_EXT1__ 1
#include <SystemConfiguration/SystemConfiguration.h>
#include <net/if.h>
// SPDX-License-Identifier: GPL-2.0 OR BSD-3-Clause
#include "mm.h"
#include "mlme.h"
#include "datapath.h"
#include "net.h"
#include <linux/usb.h>
#include <mach-o/dyld.h>
#include <readpassphrase.h>
#include <signal.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <spawn.h>

extern void kc_runtime_init(void);
extern int kc_usb_find_and_probe(const struct usb_driver *drv);
extern void kc_usb_disconnect(const struct usb_driver *drv);
extern void kc_usb_close(void);
extern bool kc_usb_gone(void);
extern char **environ;

static volatile sig_atomic_t stopping;

static void on_signal(int signal_number)
{
	(void)signal_number;
	stopping = 1;
}

static void on_disconnect(void)
{
	fputs("Disconnected by access point.\n", stderr);
	stopping = 1;
}

static int tx_frame(const unsigned char *da, unsigned short ethertype,
		    const unsigned char *payload, size_t length)
{
	if (!g_mlme.sta || g_mlme.state < MLME_ASSOCIATED)
		return -1;
	return dp_tx_frame(da, ethertype, payload, length, false);
}

static int set_firmware_directory(void)
{
	if (getenv("RTW89_FW_DIR"))
		return 0;
	char executable[PATH_MAX];
	char resolved[PATH_MAX];
	uint32_t size = sizeof(executable);
	if (_NSGetExecutablePath(executable, &size) || !realpath(executable, resolved))
		return -1;
	char *name = strrchr(resolved, '/');
	if (!name)
		return -1;
	*name = '\0';
	name = strrchr(resolved, '/');
	if (!name)
		return -1;
	strlcpy(name + 1, "firmware", sizeof(resolved) - (name + 1 - resolved));
	return setenv("RTW89_FW_DIR", resolved, 0);
}

struct gui_session {
	int fd;
	bool open, primary;
	char ssid[IEEE80211_MAX_SSID_LEN + 1];
	char password[64];
};

static bool read_exact(int fd, void *out, size_t length)
{
	char *cursor = out;
	while (length) {
		ssize_t got = read(fd, cursor, length);
		if (got < 0 && errno == EINTR)
			continue;
		if (got <= 0)
			return false;
		cursor += got;
		length -= got;
	}
	return true;
}

static bool valid_text(const char *text, size_t length)
{
	for (size_t i = 0; i < length; ++i)
		if ((unsigned char)text[i] < 0x20 || text[i] == 0x7f)
			return false;
	return true;
}

static bool open_gui_session(struct gui_session *session, const char *path, const char *uid_text)
{
	char *end;
	errno = 0;
	unsigned long uid = strtoul(uid_text, &end, 10);
	struct sockaddr_un address = { .sun_family = AF_UNIX };
	if (geteuid() || errno || !uid || uid > UINT32_MAX || end == uid_text || *end ||
	    strlcpy(address.sun_path, path, sizeof(address.sun_path)) >= sizeof(address.sun_path))
		return false;

	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0)
		return false;
	uid_t peer;
	gid_t group;
	int yes = 1;
	const struct timeval timeout = { .tv_sec = 8 };
	unsigned char header[3];
	if (connect(fd, (struct sockaddr *)&address, (socklen_t)SUN_LEN(&address)) ||
	    getpeereid(fd, &peer, &group) || peer != (uid_t)uid ||
	    fcntl(fd, F_SETFD, FD_CLOEXEC) ||
	    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) ||
	    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
	    !read_exact(fd, header, sizeof(header)))
		goto failed;

	session->open = (header[0] & 1) != 0;
	session->primary = (header[0] & 2) != 0;
	size_t name_length = header[1], pass_length = header[2];
	if (header[0] > 3 || !name_length || name_length >= sizeof(session->ssid) ||
	    (session->open ? pass_length != 0 : pass_length < 8 || pass_length >= sizeof(session->password)) ||
	    !read_exact(fd, session->ssid, name_length) || !valid_text(session->ssid, name_length) ||
	    !read_exact(fd, session->password, pass_length) || !valid_text(session->password, pass_length))
		goto failed;
	session->fd = fd;
	return true;

failed:
	close(fd);
	memset_s(session->password, sizeof(session->password), 0, sizeof(session->password));
	return false;
}

static bool gui_closed(int fd)
{
	struct pollfd socket = { .fd = fd, .events = POLLIN };
	return poll(&socket, 1, 0) > 0 && (socket.revents & (POLLHUP | POLLERR));
}

static bool enable_system_wifi(void)
{
	CFArrayRef interfaces = SCNetworkInterfaceCopyAll();
	if (!interfaces)
		return false;

	bool enabled = false;
	for (CFIndex i = 0; i < CFArrayGetCount(interfaces); ++i) {
		SCNetworkInterfaceRef interface = CFArrayGetValueAtIndex(interfaces, i);
		CFStringRef type = SCNetworkInterfaceGetInterfaceType(interface);
		CFStringRef name = SCNetworkInterfaceGetBSDName(interface);
		char port[IFNAMSIZ];
		if (!type || !CFEqual(type, kSCNetworkInterfaceTypeIEEE80211) || !name ||
		    !CFStringGetCString(name, port, sizeof(port), kCFStringEncodingUTF8))
			continue;

		pid_t child;
		char *arguments[] = {"networksetup", "-setairportpower", port, "on", NULL};
		if (!posix_spawn(&child, "/usr/sbin/networksetup", NULL, NULL, arguments, environ)) {
			int status;
			pid_t waited;
			do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
			enabled = waited == child && WIFEXITED(status) && WEXITSTATUS(status) == 0;
		}
		if (enabled)
			break;
	}
	CFRelease(interfaces);
	return enabled;
}

static void gui_online(struct gui_session *session)
{
	char ip[32];
	net_get_ip(ip, sizeof(ip));
	dprintf(session->fd, "ONLINE %s %s %d\n", net_interface(), ip, session->primary);
	while (!stopping && !kc_usb_gone()) {
		struct pollfd socket = { .fd = session->fd, .events = POLLIN };
		int ready = poll(&socket, 1, 500);
		if (ready < 0 && errno != EINTR)
			break;
		if (ready <= 0)
			continue;
		char command;
		if (read(session->fd, &command, 1) != 1 || command == 'Q')
			break;
		if (command != '0' && command != '1')
			continue;
		bool preferred = command == '1';
		if (net_set_preferred(preferred)) {
			dprintf(session->fd, "ROUTE_ERROR\n");
		} else {
			session->primary = preferred;
			dprintf(session->fd, "ROUTE %d\n", preferred);
		}
	}
}

static int connect_wifi(const char *ssid, bool open, bool primary, struct gui_session *session)
{
	char password[256] = {0};
	if (session) {
		strlcpy(password, session->password, sizeof(password));
		memset_s(session->password, sizeof(session->password), 0, sizeof(session->password));
	} else if (!open) {
		if (!readpassphrase("Wi-Fi password: ", password, sizeof(password), RPP_REQUIRE_TTY)) {
			perror("Wi-Fi password");
			return 1;
		}
		size_t length = strlen(password);
		if (length < 8 || length > 63) {
			memset_s(password, sizeof(password), 0, sizeof(password));
			fputs("Enter a WPA-Personal passphrase between 8 and 63 bytes.\n", stderr);
			return 1;
		}
	}
	net_init(tx_frame, g_mm->vif->addr);
	g_mlme.on_disconnect = on_disconnect;
	net_on_lease_lost = on_disconnect;
	if (session)
		dprintf(session->fd, "ASSOCIATING\n");
	int result = mlme_connect(ssid, open ? NULL : password);
	memset_s(password, sizeof(password), 0, sizeof(password));
	if (result) {
		fprintf(stderr, "Wi-Fi association failed (%d).\n", result);
		return 1;
	}
	if (session && gui_closed(session->fd)) {
		mlme_disconnect();
		return 1;
	}
	if (session)
		dprintf(session->fd, "ADDRESS\n");
	/* The GUI can keep the link if its preferred routes cannot be installed. */
	result = net_up(20, session ? false : primary);
	if (result) {
		fprintf(stderr, "Wi-Fi associated but network setup failed (%d).\n", result);
	} else {
		mlme_ba_start_tx(0);
		puts("Connected. Press Control-C to disconnect.");
		if (session) {
			if (primary && net_set_preferred(1)) {
				session->primary = false;
				dprintf(session->fd, "ROUTE_ERROR\n");
			}
			gui_online(session);
		} else {
			while (!stopping && !kc_usb_gone())
				sleep(1);
		}
	}
	bool removed = kc_usb_gone();
	if (removed && session) dprintf(session->fd, "USB_REMOVED\n");
	net_down();
	if (removed && session) {
		bool enabled = enable_system_wifi();
		fprintf(stderr, "[usb] system Wi-Fi %s after removal.\n", enabled ? "on" : "unavailable");
		dprintf(session->fd, "WIFI_FALLBACK %d\n", enabled);
	}
	mlme_disconnect();
	return result ? 1 : 0;
}

int main(int argc, char **argv)
{
	bool probe = argc == 2 && !strcmp(argv[1], "probe");
	bool scan_list = argc == 3 && !strcmp(argv[1], "scan") && !strcmp(argv[2], "--list");
	bool scan = (argc == 2 && !strcmp(argv[1], "scan")) || scan_list;
	bool gui = argc == 4 && !strcmp(argv[1], "gui-session");
	struct gui_session session = { .fd = -1 };
	bool connect = argc >= 3 && argc <= 5 && !strcmp(argv[1], "connect");
	bool open = false, primary = false;
	if (connect) {
		size_t length = strlen(argv[2]);
		if (!length || length > IEEE80211_MAX_SSID_LEN)
			connect = false;
		for (int i = 3; connect && i < argc; ++i) {
			if (!open && !strcmp(argv[i], "--open")) open = true;
			else if (!primary && !strcmp(argv[i], "--default-route")) primary = true;
			else connect = false;
		}
	}
	if (!probe && !scan && !connect && !gui) {
		fprintf(stderr, "Usage: %s probe|scan [--list]|connect SSID [--open] [--default-route]\n", argv[0]);
		return 64;
	}
	if ((connect || gui) && geteuid() != 0) {
		fputs("Opening a macOS utun interface requires sudo.\n", stderr);
		return 77;
	}
	if (set_firmware_directory()) {
		fputs("Cannot locate firmware/ beside bin/.\n", stderr);
		return 1;
	}

	if (gui && !open_gui_session(&session, argv[2], argv[3])) {
		fputs("Cannot establish the private GUI session.\n", stderr);
		return 1;
	}
	setvbuf(stdout, NULL, _IOLBF, 0);
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	kc_runtime_init();
	int result = kc_usb_find_and_probe(kc_usb_driver_ptr);
	if (result) {
		fprintf(stderr, "USB or firmware initialization failed (%d).\n", result);
		kc_usb_close();
		goto finished;
	}
	if (probe) {
		puts("Archer TX50UH initialized over USB.");
	} else {
		result = mm_up();
		if (result) {
			fprintf(stderr, "Starting the Wi-Fi radio failed (%d).\n", result);
		} else if (scan) {
			result = mlme_scan(NULL);
			if (!result)
				mlme_dump_bss(scan_list);
			else
				fprintf(stderr, "Wi-Fi scan failed (%d).\n", result);
		} else {
			result = gui ? connect_wifi(session.ssid, session.open, session.primary, &session) :
			               connect_wifi(argv[2], open, primary, NULL);
		}
		if (g_mm->started)
			mm_down();
	}
	kc_usb_disconnect(kc_usb_driver_ptr);
	kc_usb_close();

finished:
	if (gui) {
		memset_s(session.password, sizeof(session.password), 0, sizeof(session.password));
		dprintf(session.fd, "EXIT %d\n", result);
		close(session.fd);
	}
	return result ? 1 : 0;
}
