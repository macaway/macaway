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

// The kernel on the disk, part of the NixOS system that /init starts.
#define DISK_KERNEL "/nix/var/nix/profiles/system/macaway-kernel/Image"
// Replaces libkrun's default command line for our kernel, as that has `nomodule`.
#define KERNEL_CMDLINE "panic=-1 console=hvc0 rw quiet"
// NixOS's /init runs as PID 1. The kernel passes TERM on to it.
#define ROOT_CMDLINE "root=/dev/vda rootfstype=ext4 rootwait init=/init TERM=%s"

// Virtio's feature bits for checksums, TCP and UDP offloads.
#define NET_FEATURES (1 << 0 | 1 << 1 | 1 << 7 | 1 << 10 | 1 << 11 | 1 << 14)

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

static KrunError err;

static bool print(void *data, KrunStr s) {
    (void)data;
    return fwrite(s.data, 1, s.len, stderr) == s.len;
}

static void check(const char *what) {
    if (!err) return;
    static const KrunPushStrVtable vtable = KRUN_VTABLE(KrunPushStrVtable, .drop = NULL, .push = print);
    KrunVtableHandle out = KRUN_TEMP_OBJ(KRUN_PUSH_STR_TYPE_TAG, &vtable, NULL);
    fprintf(stderr, "vm: %s: ", what);
    krun_error_message(err, &out);
    fputc('\n', stderr);
    exit(1);
}
#define CHECK(call) (call); check(#call)

static const char *tmpdir(void) {
    const char *tmp = getenv("TMPDIR");
    return tmp ? tmp : "/tmp";
}

// Runs a program without its input and output, and returns its exit code.
static int run(char *const argv[]) {
    pid_t pid = fork();
    if (pid < 0) die("fork");
    if (pid == 0) {
        int null = open("/dev/null", O_RDWR);
        if (null < 0 || dup2(null, 0) < 0 || dup2(null, 1) < 0) _exit(127);
        int err = fcntl(2, F_DUPFD_CLOEXEC, 3);
        dup2(null, 2);
        execvp(argv[0], argv);
        dprintf(err, "vm: exec %s: %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR) die("waitpid");
    return WIFEXITED(status) ? WEXITSTATUS(status) : 127;
}

// Copies the kernel from the disk to a new temporary file. Returns false if the disk has none.
static bool read_disk_kernel(const char *disk, char *file, size_t size) {
    // After a crash, the current system may only be in the journal. 1: it was replayed.
    int status = run((char *[]){"e2fsck", "-y", "-E", "journal_only", (char *)disk, NULL});
    if (status > 1) {
        fprintf(stderr, "vm: cannot read the filesystem of %s (e2fsck: %d)\n", disk, status);
        exit(1);
    }
    snprintf(file, size, "%s/vm-kernel-XXXXXX", tmpdir());
    int fd = mkstemp(file);
    if (fd < 0) die(file);
    char command[1200];
    snprintf(command, sizeof(command), "dump " DISK_KERNEL " \"%s\"", file);
    status = run((char *[]){"debugfs", "-R", command, (char *)disk, NULL}); // 0 also without a kernel
    struct stat st;
    if (status == 0 && stat(file, &st) == 0 && st.st_size > 0) {
        close(fd);
        return true;
    }
    close(fd);
    unlink(file);
    if (status != 0) exit(1);
    return false;
}

#ifdef __APPLE__
// Starts gvproxy (user mode networking, as passt is Linux-only) and writes the
// path of its socket to `sock`. gvproxy does not notice when this process exits,
// so a helper process waits for that and stops it.
static void start_gvproxy(char *sock, size_t size) {
    const char *tmp = tmpdir();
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
    fprintf(stderr,
            "usage: %s [OPTION...] DISK\n"
            "  --cpus N        virtual CPUs (4)\n"
            "  --memory MIB    memory (4096)\n"
            "  --no-terminal   drop the output of the console\n"
            "  --nested-virt   let the guest use KVM\n"
            "  --swap FILE     swap for the guest\n"
            "  --kernel FILE   start this kernel instead of the one on the disk\n"
            "  --share DIR     share DIR with the guest, read-only, as virtiofs \"share\"\n"
            "  --pool DIR      memory that the guest shares with wulkan-host\n",
            name);
    exit(2);
}

int main(int argc, char **argv) {
    static const struct option options[] = {
        {"cpus", required_argument, NULL, 'c'},
        {"memory", required_argument, NULL, 'm'},
        {"no-terminal", no_argument, NULL, 'n'},
        {"nested-virt", no_argument, NULL, 'v'},
        {"swap", required_argument, NULL, 's'},
        {"kernel", required_argument, NULL, 'k'},
        {"share", required_argument, NULL, 'd'},
        {"pool", required_argument, NULL, 'p'},
        {NULL, 0, NULL, 0},
    };
    int cpus = 4, memory = 4096;
    bool terminal = true, nested_virt = false;
    const char *swap = NULL, *kernel = NULL, *share = NULL, *pool = NULL;
    for (int o; (o = getopt_long(argc, argv, "", options, NULL)) != -1;) {
        if (o == 'c') cpus = atoi(optarg);
        else if (o == 'm') memory = atoi(optarg);
        else if (o == 'n') terminal = false;
        else if (o == 'v') nested_virt = true;
        else if (o == 's') swap = optarg;
        else if (o == 'k') kernel = optarg;
        else if (o == 'd') share = optarg;
        else if (o == 'p') pool = optarg;
        else usage(argv[0]);
    }
    if (optind != argc - 1 || cpus < 1 || cpus > UINT8_MAX || memory < 1) usage(argv[0]);
    const char *disk = argv[optind];
    if (nested_virt && !krun_check_nested_virt()) {
        fprintf(stderr, "vm: this computer has no nested virtualization, which needs an Apple M3 or newer\n");
        exit(1);
    }
    umask(077); // who can open the sockets is root in the guest

    // Two VMs writing to one image corrupt it.
    int lock = open(disk, O_RDWR | O_CLOEXEC);
    if (lock < 0) die(disk);
    if (flock(lock, LOCK_EX | LOCK_NB) < 0) die("disk is in use");
    if (swap) {
        int fd = open(swap, O_RDWR | O_CLOEXEC);
        if (fd < 0) die(swap);
        if (flock(fd, LOCK_EX | LOCK_NB) < 0) die("swap file is in use");
        // Because of the macOS bug below.
        if (lseek(fd, 0, SEEK_HOLE) != lseek(fd, 0, SEEK_END)) {
            fprintf(stderr, "vm: %s has holes, delete it and macaway writes it in full\n", swap);
            exit(1);
        }
    }

    char disk_kernel[1024];
    bool from_disk = !kernel && read_disk_kernel(disk, disk_kernel, sizeof(disk_kernel));
    if (from_disk) kernel = disk_kernel;
    else if (!kernel) fprintf(stderr, "vm: the disk has no kernel, starting libkrun's\n");

#ifdef __APPLE__
    // Without a role, macOS ignores the priority that libkrun gives the virtual CPUs.
    task_category_policy_data_t role = {.role = TASK_DEFAULT_APPLICATION};
    task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY, (task_policy_t)&role, TASK_CATEGORY_POLICY_COUNT);
#endif

    CHECK(krun_init_log(-1, KRUN_LOG_LEVEL_ERROR, KRUN_LOG_STYLE_AUTO, 0, &err));
    KrunMmioDeviceManager devices = krun_mmio_device_manager_new();

    KrunConsoleBuilder consoles = krun_console_device_builder();
    if (terminal) {
        CHECK(krun_console_builder_add_default_console(consoles, 0, 1, 2, &err));
    } else {
        int null = open("/dev/null", O_WRONLY | O_CLOEXEC);
        if (null < 0) die("/dev/null");
        CHECK(krun_console_builder_add_inout_port(consoles, KRUN_STR(""), -1, null, &(KrunTermSize){0}, &err));
    }
    KrunConsoleDevice console = CHECK(krun_console_builder_build(consoles, &err));
    krun_mmio_device_manager_add(devices, console);

    KrunRngDevice rng = CHECK(krun_rng_device_new(&err));
    krun_mmio_device_manager_add(devices, rng);

    // Gives memory that the guest frees back to the host. macOS only takes it back in this mode.
    KrunBalloonDevice balloon = CHECK(krun_balloon_device_new(&err));
    krun_balloon_device_set_free_page_reporting_mode(balloon, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE);
    krun_mmio_device_manager_add(devices, balloon);

    if (share) {
        KrunFsDevice fs = CHECK(krun_fs_device_new_read_only(KRUN_STR("share"), KRUN_PATH(share), &err));
        krun_mmio_device_manager_add(devices, fs);
    }
    // The memory is files in this directory.
    if (pool) {
        if (mkdir(pool, 0700) < 0 && errno != EEXIST) die(pool);
        KrunFsDevice fs = CHECK(krun_fs_device_new(KRUN_STR("wulkan"), KRUN_PATH(pool), &err));
        krun_fs_device_set_dax_window_size(fs, POOL_WINDOW_SIZE);
        krun_mmio_device_manager_add(devices, fs);
    }

    // Do not turn on direct I/O on macOS: a direct read from a hole in the image can zero other
    // memory of the guest (github.com/utmapp/UTM/issues/4840, seen on macOS 27.2.1).
    KrunBlockDevice root = CHECK(krun_block_device_new(KRUN_STR("root"), KRUN_PATH(disk), KRUN_DISK_FORMAT_RAW, &err));
    krun_mmio_device_manager_add(devices, root);
    // Optional: swap for the guest, which is /dev/disk/by-id/virtio-swap there. Direct I/O, or
    // the host's file cache would keep the pages in memory. It is safe as the file has no holes.
    if (swap) {
        KrunBlockDevice dev = CHECK(krun_block_device_new(KRUN_STR("swap"), KRUN_PATH(swap), KRUN_DISK_FORMAT_RAW, &err));
        krun_block_device_set_direct_io(dev, true);
        krun_mmio_device_manager_add(devices, dev);
    }

    // The guest configures the network itself.
    uint8_t mac[] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee};
#ifdef __APPLE__
    char net_sock[104]; // the size of sockaddr_un.sun_path
    start_gvproxy(net_sock, sizeof(net_sock));
    KrunNetDevice net = CHECK(krun_net_device_new_unixgram_path(KRUN_STR("net0"), KRUN_PATH(net_sock), mac,
                                                                NET_FEATURES, KRUN_NET_FLAGS_VFKIT, &err));
#else
    KrunNetDevice net = CHECK(krun_net_device_new_unixstream_fd(KRUN_STR("net0"), start_passt(), mac,
                                                                NET_FEATURES, 0, &err));
#endif
    krun_mmio_device_manager_add(devices, net);

    // Plain vsock, without TSI (libkrun's socket forwarding): the network is virtio-net.
    KrunVsockDevice vsock = CHECK(krun_vsock_device_new(3, 0, &err));
    krun_vsock_device_add_unix_port(vsock, VSOCK_TO_HOST_PORT, KRUN_PATH(VSOCK_TO_HOST_SOCK), false);
    static const struct {
        uint32_t port;
        const char *sock;
    } listeners[] = {
        {VSOCK_TO_GUEST_PORT, VSOCK_TO_GUEST_SOCK}, {VSOCK_WULKAN_PORT, VSOCK_WULKAN_SOCK},
        {VSOCK_RDP_PORT, VSOCK_RDP_SOCK},           {VSOCK_SSH_PORT, VSOCK_SSH_SOCK},
        {VSOCK_USB_PORT, VSOCK_USB_SOCK},
    };
    for (size_t i = 0; i < sizeof(listeners) / sizeof(*listeners); i++) {
        unlink(listeners[i].sock); // left over from the last run
        krun_vsock_device_add_unix_port(vsock, listeners[i].port, KRUN_PATH(listeners[i].sock), true);
    }
    krun_mmio_device_manager_add(devices, vsock);

    KrunPayload payload = CHECK(kernel ? krun_payload_load_external(KRUN_PATH(kernel), KRUN_KERNEL_FORMAT_RAW,
                                                                    KRUN_PATH(NULL), KRUN_STR(KERNEL_CMDLINE), &err)
                                       : krun_payload_load_krunfw(&err));
    const char *term = getenv("TERM");
    char cmdline[256];
    snprintf(cmdline, sizeof(cmdline), ROOT_CMDLINE, term ? term : "vt100");
    krun_payload_append_cmdline(payload, KRUN_STR(cmdline));

    KrunVmmBuilder builder = krun_vmm_builder_new();
    CHECK(krun_vmm_builder_vcpus(builder, cpus, &err));
    CHECK(krun_vmm_builder_ram_mib(builder, memory, &err));
    krun_vmm_builder_nested_virt(builder, nested_virt);
    krun_vmm_builder_payload(builder, payload);
    krun_vmm_builder_devices(builder, devices);
    KrunVmm vmm = krun_vmm_builder_build(builder, &err);
    if (from_disk) unlink(disk_kernel); // it is in the guest's memory now
    check("krun_vmm_builder_build");

    // Only returns on error; otherwise it exits the process when the VM stops.
    CHECK(krun_vmm_run_and_exit(vmm, &err));
    return 1;
}
