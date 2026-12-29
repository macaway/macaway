// Boots an ext4 disk image in a libkrun microVM, with the console on this terminal.
#define _GNU_SOURCE
#include <fcntl.h>
#include <libkrun.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <unistd.h>

#define VCPUS 4
#define RAM_MIB 4096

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

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s DISK [COMMAND [ARG...]]\n", argv[0]);
        return 2;
    }
    const char *disk = argv[1];
    char *shell[] = {"/bin/sh", "-l", NULL};
    // libkrun passes arguments on the kernel command line: they cannot contain
    // double quotes, and the total length is limited.
    char **cmd = argc > 2 ? argv + 2 : shell;
    // /init is a whole system (NixOS): it runs as PID 1 and configures the
    // network itself. Anything else runs under libkrun's init.
    int boot = strcmp(cmd[0], "/init") == 0;

    // Two VMs writing to one image corrupt it.
    int lock = open(disk, O_RDWR | O_CLOEXEC);
    if (lock < 0) die(disk);
    if (flock(lock, LOCK_EX | LOCK_NB) < 0) die("disk is in use");

    CHECK(krun_set_log_level(KRUN_LOG_LEVEL_ERROR));
    int ctx = krun_create_ctx();
    CHECK(ctx);
    CHECK(krun_set_vm_config(ctx, VCPUS, RAM_MIB));

    // Optional: boot this kernel Image instead of libkrunfw's.
    const char *kernel = getenv("VM_KERNEL");
    if (kernel) CHECK(krun_set_kernel(ctx, kernel, KRUN_KERNEL_FORMAT_RAW, NULL, KERNEL_CMDLINE));
    // Optional: share this directory with the guest, read-only, as virtiofs "share".
    const char *share = getenv("VM_SHARE");
    if (share) CHECK(krun_add_virtiofs3(ctx, "share", share, 0, true));

    CHECK(krun_add_disk(ctx, "root", disk, false));
    CHECK(krun_set_root_disk_remount(ctx, "/dev/vda", "ext4", NULL));

    uint8_t mac[] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee};
    CHECK(krun_add_net_unixstream(ctx, NULL, start_passt(), mac, COMPAT_NET_FEATURES,
                                  boot ? 0 : NET_FLAG_DHCP_CLIENT));

    // Plain vsock, without TSI (libkrun's socket forwarding): the network is virtio-net.
    CHECK(krun_disable_implicit_vsock(ctx));
    CHECK(krun_add_vsock(ctx, 0));
    CHECK(krun_add_vsock_port2(ctx, VSOCK_TO_HOST_PORT, VSOCK_TO_HOST_SOCK, false));
    unlink(VSOCK_TO_GUEST_SOCK); // left over from the last run
    CHECK(krun_add_vsock_port2(ctx, VSOCK_TO_GUEST_PORT, VSOCK_TO_GUEST_SOCK, true));

    const char *host_term = getenv("TERM");
    char term[128];
    snprintf(term, sizeof(term), "TERM=%s", host_term ? host_term : "vt100");
    const char *env[] = {
        "HOME=/root",
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "HOSTNAME=workvm",
        term,
        boot ? "KRUN_INIT_PID1=1" : NULL,
        NULL,
    };
    CHECK(krun_set_workdir(ctx, "/root"));
    CHECK(krun_set_exec(ctx, cmd[0], (const char *const *)(cmd + 1), env));

    // Only returns on error; otherwise it exits the process when the VM stops.
    CHECK(krun_start_enter(ctx));
    return 1;
}
