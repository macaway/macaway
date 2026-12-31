// Boots a NixOS disk image in a libkrun microVM, with the console on this terminal.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <libkrun.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

// For VM_KERNEL: libkrun's default command line, without `nomodule`.
#define KERNEL_CMDLINE \
    "reboot=k panic=-1 panic_print=0 console=hvc0 rootfstype=virtiofs rw quiet no-kvmapf " \
    "init=/init.krun"

// The guest connects to CID 2 on this port and reaches a host listener on the socket.
#define VSOCK_TO_HOST_PORT 1024
#define VSOCK_TO_HOST_SOCK "vsock-host.sock"
// The guest listens on this port, and the host connects to the socket.
#define VSOCK_TO_GUEST_PORT 1025
#define VSOCK_TO_GUEST_SOCK "vsock-guest.sock"
// wulkand in the guest listens on this port for its host (wulkan-host).
#define VSOCK_WULKAN_PORT 6432
#define VSOCK_WULKAN_SOCK "vsock-wulkan.sock"
// macawayd in the guest listens on this port for the viewer (sdl-freerdp).
#define VSOCK_RDP_PORT 3389
#define VSOCK_RDP_SOCK "vsock-rdp.sock"
// sshd in the guest, for vm-shell. It asks for no password.
#define VSOCK_SSH_PORT 22
#define VSOCK_SSH_SOCK "vsock-ssh.sock"
// The guest attaches a USB device per connection, for vm-usb.
#define VSOCK_USB_PORT 3240
#define VSOCK_USB_SOCK "vsock-usb.sock"
// Address space for files that the guest maps directly (DAX).
#define POOL_WINDOW_SIZE (5120ULL << 20)

static void die(const char *what) {
    perror(what);
    exit(1);
}

static void check(int32_t ret, const char *what) {
    if (ret < 0) {
        fprintf(stderr, "vm: %s: %s\n", what, strerror(-ret));
        exit(1);
    }
}
#define CHECK(call) check((call), #call)

#ifdef __APPLE__
// Starts gvproxy (user mode networking, as passt is Linux-only) and writes the
// path of its socket to `sock`. gvproxy does not notice when this process exits,
// so a helper process waits for that and stops it.
static void start_gvproxy(char *sock, size_t size) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp) tmp = "/tmp";
    if (snprintf(sock, size, "%s/vm-net-%d.sock", tmp, getpid()) >= (int)size) {
        fprintf(stderr, "vm: TMPDIR is too long for a socket path\n");
        exit(1);
    }
    char url[128], log[128];
    snprintf(url, sizeof(url), "unixgram://%s", sock);
    snprintf(log, sizeof(log), "%s/vm-gvproxy.log", tmp);

    // Only this process keeps the write end, so the helper reads EOF when it exits.
    int alive[2];
    if (pipe(alive) < 0) die("pipe");
    fcntl(alive[1], F_SETFD, FD_CLOEXEC);

    pid_t proxy = fork();
    if (proxy < 0) die("fork");
    if (proxy == 0) {
        setsid(); // no signals from the terminal
        if (!freopen("/dev/null", "r", stdin) || !freopen(log, "w", stdout) || dup2(1, 2) < 0)
            die(log);
        execlp("gvproxy", "gvproxy", "-listen-vfkit", url, "-ssh-port", "-1", (char *)NULL);
        die("exec gvproxy");
    }
    pid_t helper = fork();
    if (helper < 0) die("fork");
    if (helper == 0) {
        setsid();
        close(alive[1]);
        char c;
        while (read(alive[0], &c, 1) < 0 && errno == EINTR) {}
        kill(proxy, SIGTERM);
        unlink(sock);
        _exit(0);
    }
    close(alive[0]);

    for (int i = 0; access(sock, F_OK) < 0; i++) {
        if (i == 500 || waitpid(proxy, NULL, WNOHANG) == proxy) {
            fprintf(stderr, "vm: gvproxy did not start, see %s\n", log);
            exit(1);
        }
        usleep(10000);
    }
}
#else
// Starts passt (user mode networking) and returns our end of its socket.
// passt exits when the socket closes, which happens when this process exits.
static int start_passt(void) {
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) < 0) die("socketpair");

    pid_t pid = fork();
    if (pid < 0) die("fork");
    if (pid == 0) {
        close(fds[0]);
        char fd[16];
        snprintf(fd, sizeof(fd), "%d", fds[1]);
        execlp("passt", "passt", "--quiet", "--foreground", "--fd", fd, (char *)NULL);
        die("exec passt");
    }

    close(fds[1]);
    return fds[0];
}
#endif

static void usage(const char *name) {
    fprintf(stderr, "usage: %s [--cpus N] [--memory MIB] [--no-terminal] DISK\n", name);
    exit(2);
}

int main(int argc, char **argv) {
    static const struct option options[] = {
        {"cpus", required_argument, NULL, 'c'},
        {"memory", required_argument, NULL, 'm'},
        {"no-terminal", no_argument, NULL, 'n'},
        {NULL, 0, NULL, 0},
    };
    int cpus = 4, memory = 4096;
    bool terminal = true;
    for (int o; (o = getopt_long(argc, argv, "", options, NULL)) != -1;) {
        if (o == 'c') cpus = atoi(optarg);
        else if (o == 'm') memory = atoi(optarg);
        else if (o == 'n') terminal = false;
        else usage(argv[0]);
    }
    if (optind != argc - 1 || cpus < 1 || cpus > UINT8_MAX || memory < 1) usage(argv[0]);
    const char *disk = argv[optind];
    umask(077); // who can open the sockets is root in the guest

    // Two VMs writing to one image corrupt it.
    int lock = open(disk, O_RDWR | O_CLOEXEC);
    if (lock < 0) die(disk);
    if (flock(lock, LOCK_EX | LOCK_NB) < 0) die("disk is in use");

#ifdef __APPLE__
    // Without a role, macOS ignores the priority that libkrun gives the virtual CPUs.
    task_category_policy_data_t role = {.role = TASK_DEFAULT_APPLICATION};
    task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY, (task_policy_t)&role, TASK_CATEGORY_POLICY_COUNT);
#endif

    CHECK(krun_set_log_level(KRUN_LOG_LEVEL_ERROR));
    int ctx = krun_create_ctx();
    CHECK(ctx);
    CHECK(krun_set_vm_config(ctx, cpus, memory));
    if (!terminal) CHECK(krun_set_console_output(ctx, "/dev/null"));

    // Optional: boot this kernel Image instead of libkrunfw's.
    const char *kernel = getenv("VM_KERNEL");
    if (kernel) CHECK(krun_set_kernel(ctx, kernel, KRUN_KERNEL_FORMAT_RAW, NULL, KERNEL_CMDLINE));
    // Optional: share this directory with the guest, read-only, as virtiofs "share".
    const char *share = getenv("VM_SHARE");
    if (share) CHECK(krun_add_virtiofs3(ctx, "share", share, 0, true));
    // Optional: memory that wulkand shares with its host, as files in this directory.
    const char *pool = getenv("VM_POOL");
    if (pool) {
        if (mkdir(pool, 0700) < 0 && errno != EEXIST) die(pool);
        CHECK(krun_add_virtiofs3(ctx, "wulkan", pool, POOL_WINDOW_SIZE, false));
    }

    // Do not use krun_add_disk3 with direct_io on macOS: a direct read from a hole in the image can
    // zero other memory of the guest (github.com/utmapp/UTM/issues/4840, seen on macOS 27.2.1).
    CHECK(krun_add_disk(ctx, "root", disk, false));
    CHECK(krun_set_root_disk_remount(ctx, "/dev/vda", "ext4", NULL));

    // The guest configures the network itself.
    uint8_t mac[] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee};
#ifdef __APPLE__
    char net_sock[104]; // the size of sockaddr_un.sun_path
    start_gvproxy(net_sock, sizeof(net_sock));
    CHECK(krun_add_net_unixgram(ctx, net_sock, -1, mac, COMPAT_NET_FEATURES, NET_FLAG_VFKIT));
#else
    CHECK(krun_add_net_unixstream(ctx, NULL, start_passt(), mac, COMPAT_NET_FEATURES, 0));
#endif

    // Plain vsock, without TSI (libkrun's socket forwarding): the network is virtio-net.
    CHECK(krun_disable_implicit_vsock(ctx));
    CHECK(krun_add_vsock(ctx, 0));
    CHECK(krun_add_vsock_port2(ctx, VSOCK_TO_HOST_PORT, VSOCK_TO_HOST_SOCK, false));
    unlink(VSOCK_TO_GUEST_SOCK); // left over from the last run
    CHECK(krun_add_vsock_port2(ctx, VSOCK_TO_GUEST_PORT, VSOCK_TO_GUEST_SOCK, true));
    unlink(VSOCK_WULKAN_SOCK);
    CHECK(krun_add_vsock_port2(ctx, VSOCK_WULKAN_PORT, VSOCK_WULKAN_SOCK, true));
    unlink(VSOCK_RDP_SOCK);
    CHECK(krun_add_vsock_port2(ctx, VSOCK_RDP_PORT, VSOCK_RDP_SOCK, true));
    unlink(VSOCK_SSH_SOCK);
    CHECK(krun_add_vsock_port2(ctx, VSOCK_SSH_PORT, VSOCK_SSH_SOCK, true));
    unlink(VSOCK_USB_SOCK);
    CHECK(krun_add_vsock_port2(ctx, VSOCK_USB_PORT, VSOCK_USB_SOCK, true));

    const char *host_term = getenv("TERM");
    char term[128];
    snprintf(term, sizeof(term), "TERM=%s", host_term ? host_term : "vt100");
    // NixOS's /init runs as PID 1 instead of as a child of libkrun's init.
    const char *env[] = {term, "KRUN_INIT_PID1=1", NULL};
    const char *args[] = {NULL};
    CHECK(krun_set_exec(ctx, "/init", args, env));

    // Only returns on error; otherwise it exits the process when the VM stops.
    CHECK(krun_start_enter(ctx));
    return 1;
}
