#!/usr/bin/env python3
"""Runs the VM on a Mac: vm, wulkan-host, and vm-usb for each USB device. Ctrl-C
shuts the VM down, a second Ctrl-C kills it. Run macaway-viewer to see the
desktop.

It works in the directory of CONFIG."""
import argparse
import fcntl
import json
import os
import shlex
import signal
import subprocess
import sys
import threading
import time

BIN = os.path.dirname(os.path.abspath(__file__))  # has all programs, see flake.nix
SSH = ["ssh", "-o", "ProxyCommand=nc -U vsock-ssh.sock", "-o", "StrictHostKeyChecking=no",
       "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "-o", "ConnectTimeout=2", "root@vm"]


def read_config(path):
    config = {"disk": None, "cpus": 4, "memory_mib": 4096, "swap_mib": 0, "nested_virt": False, "usb": []}
    with open(path) as f:
        given = json.load(f)
    unknown = given.keys() - config.keys()
    if unknown:
        sys.exit(f"{path}: unknown settings: {', '.join(sorted(unknown))}")
    config.update(given)
    if not config["disk"]:
        sys.exit(f"{path}: disk is missing")
    return config


def share_usb(devices):
    """Runs as root, so that sudo asks only once. Gives the devices to the VM, again
    whenever they are plugged in. stdin has a line when the guest is up, and ends
    with the main process, which may not send signals to root's processes."""
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, lambda *_: None)  # SIG_IGN would apply to vm-usb too
    print("root", flush=True)
    os.dup2(2, 1)
    if not sys.stdin.readline():
        return
    running = {}
    lock = threading.Lock()
    stopping = False

    def share(device):
        last = None
        while True:
            with lock:
                if stopping:
                    return
                p = running[device] = subprocess.Popen(
                    [f"{BIN}/vm-usb", device], stdin=subprocess.DEVNULL, stderr=subprocess.PIPE,
                    universal_newlines=True, start_new_session=True)
            error = p.communicate()[1]
            if error != last:
                sys.stderr.write(error)
            last = error
            time.sleep(2)

    threads = [threading.Thread(target=share, args=(d,)) for d in devices]
    for t in threads:
        t.start()
    sys.stdin.read()
    with lock:
        stopping = True
        for p in running.values():
            p.terminate()  # gives the device back to the Mac
    for t in threads:
        t.join()


def guest_answers():
    return subprocess.call(SSH + ["true"], stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           start_new_session=True) == 0


def check_disk(path):
    """Exits if a VM uses the disk. `vm` locks it too, but fails only after this
    script asked for the password, and then found the other VM's sockets."""
    try:
        with open(path) as f:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(f"{path} is in use, so its VM is already running. `vm-shell poweroff` stops it.")
    except OSError as e:
        sys.exit(f"{path}: {e.strerror}")


def make_swap(path, size):
    """Writes the whole file, as `vm` refuses one with holes."""
    if os.path.exists(path) and os.path.getsize(path) == size:
        return
    print(f"writing {path}", flush=True)
    new = path + ".tmp"
    try:
        with open(new, "wb") as f:
            os.chmod(new, 0o600)
            for _ in range(size >> 20):
                f.write(bytes(1 << 20))
        os.replace(new, path)
    except OSError as e:
        sys.exit(f"{path}: {e.strerror}")
    finally:
        if os.path.exists(new):
            os.unlink(new)
    subprocess.call(["tmutil", "addexclusion", path], stdout=subprocess.DEVNULL)  # no backups


def run(config, kernel):
    check_disk(config["disk"])
    swap = []
    if config["swap_mib"]:
        path = os.path.join(os.path.dirname(config["disk"]), "swap.img")
        make_swap(path, config["swap_mib"] << 20)
        swap = ["--swap", path]

    # `kill` and closing the terminal are like Ctrl-C.
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    signal.signal(signal.SIGHUP, signal.default_int_handler)
    children = []

    def start(*command):
        # In a session of its own, or Ctrl-C would reach it too.
        p = subprocess.Popen(command, start_new_session=True, stdin=subprocess.DEVNULL)
        children.append(p)
        return p

    usb = None
    if config["usb"]:
        # First, as it asks for the password. In this session, for the terminal.
        usb = subprocess.Popen(["sudo", sys.executable, os.path.abspath(__file__), "--share-usb", *config["usb"]],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        if not usb.stdout.readline():
            sys.exit("no root for the USB devices")
    try:
        vm = start(f"{BIN}/vm", "--no-terminal", "--cpus", str(config["cpus"]), "--memory", str(config["memory_mib"]),
                   "--pool", "pool", *["--nested-virt"] * config["nested_virt"], *swap,
                   *(["--kernel", kernel] if kernel else []), config["disk"])
        wulkan = None
        ready = stopping = poweroff = False
        clock = time.time() - time.monotonic()
        while vm.poll() is None:
            try:
                if stopping:
                    if not poweroff and guest_answers():
                        poweroff = True
                        start(*SSH, "poweroff")
                else:
                    if wulkan is None or wulkan.poll() is not None:
                        wulkan = start(f"{BIN}/wulkan-host", "pool")
                    if not ready and guest_answers():
                        ready = True
                        if usb:
                            usb.stdin.write(b"\n")
                        print(f"the VM is up, `macaway-viewer {shlex.quote(os.getcwd())}` shows its desktop", flush=True)
                    # monotonic() and the guest's clock stand still while the Mac sleeps.
                    slept = time.time() - time.monotonic() - clock
                    clock += slept
                    if ready and slept > 2:
                        start(*SSH, "date", "-s", f"@{time.time():.3f}")
                time.sleep(1)
            except KeyboardInterrupt:
                if stopping:
                    break
                stopping = True
                print("\nshutting the VM down, press Ctrl-C again to kill it", flush=True)
        return vm.poll() or 0
    finally:
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(s, signal.SIG_IGN)
        if usb:
            usb.stdin.close()
            usb.wait()
        for p in children:
            if p.poll() is None:
                p.terminate()
        for p in children:
            p.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("config", nargs="?", help="JSON file with the settings, see macaway.json")
    group.add_argument("--share-usb", nargs="+", help=argparse.SUPPRESS)
    parser.add_argument("--kernel", metavar="FILE", help="start this kernel instead of the one on the disk")
    args = parser.parse_args()
    if args.share_usb:
        return share_usb(args.share_usb)
    config = read_config(args.config)
    if args.kernel:
        if not os.path.isfile(args.kernel):
            sys.exit(f"{args.kernel}: no such file")
        args.kernel = os.path.abspath(args.kernel)
    os.chdir(os.path.dirname(os.path.abspath(args.config)))
    return run(config, args.kernel)


try:
    sys.exit(main())
except KeyboardInterrupt:
    sys.exit(130)
