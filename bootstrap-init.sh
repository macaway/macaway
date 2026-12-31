#!/bin/busybox sh
# PID 1 of the temporary VM of bootstrap-image.sh: builds the guest from the
# repository in the share "share", and copies it to the share "wulkan".
export PATH=/bin HOME=/root TERM=dumb # dumb: no progress bar
/bin/busybox --install -s /bin

build() {
    set -e
    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    mountpoint -q /dev || mount -t devtmpfs devtmpfs /dev
    mkdir -p /dev/pts /dev/shm
    mount -t devpts devpts /dev/pts
    mount -t tmpfs tmpfs /dev/shm
    ln -sfn /proc/self/fd /dev/fd
    chmod 1777 /tmp
    mount -t virtiofs -o ro share /repo
    mount -t virtiofs wulkan /out

    # The addresses that gvproxy gives to the VM.
    ip link set lo up
    ip addr add 192.168.127.2/24 dev eth0
    ip link set eth0 up
    ip route add default via 192.168.127.1
    echo nameserver 192.168.127.1 > /etc/resolv.conf

    echo root:x:0:0::/root:/bin/sh > /etc/passwd
    echo root:x:0: > /etc/group
    users=
    for i in $(seq 32); do
        echo "nixbld$i:x:$((30000 + i)):30000::/var/empty:/bin/false" >> /etc/passwd
        users=$users,nixbld$i
    done
    echo "nixbld:x:30000:${users#,}" >> /etc/group

    export NIX_SSL_CERT_FILE=/etc/ca-bundle.crt
    export NIX_CONFIG='experimental-features = nix-command flakes
max-jobs = auto
build-users-group = nixbld'
    git=$(cat /etc/git-path)
    nix build --no-link "$git"
    export PATH=$PATH:$git/bin
    nix build -L -o /root/guest path:/repo#packages.aarch64-linux.guest
    echo "copying the image"
    cp -L /root/guest/nixos.img /root/guest/Image /out/
    touch /out/done
}

(build)
sync
poweroff -f
