#!/usr/bin/env python3
"""Stands in for wulkan-host.exe: speaks its protocol and renders nothing.

usage: dummy-host.py POOL_DIR

Connects to wulkand in the VM, answers the handshake with a made-up Venus capset,
hands out memory of the pool and signals every fence at once. It logs each
message, and how many bytes the guest wrote into its buffers.
"""

import mmap
import os
import socket
import struct
import sys
import time

SOCK = "vsock-wulkan.sock"  # vm.c connects it to the guest's vsock port 6432

# proto/wulkan_proto.h of wulkand
MSG = struct.Struct("<IIIIQ")  # type, len, ctx, ring, seq
HELLO = struct.Struct("<IIQ256s")  # version, pad, pool size, section name
BLOB_CREATE = struct.Struct("<IIQQ")  # resource, flags, blob id, size
BLOB_CREATED = struct.Struct("<iIQ")  # error, pad, pool offset
NAMES = {
    1: "HELLO", 2: "CTX_CREATE", 3: "CTX_DESTROY", 4: "SUBMIT", 5: "BLOB_CREATE",
    6: "CTX_ATTACH", 7: "CTX_DETACH", 8: "RES_UNREF",
    100: "CAPSET", 101: "BLOB_CREATED", 102: "FENCE",
}
TYPES = {name: number for number, name in NAMES.items()}
MAPPABLE = 1  # VIRTGPU_BLOB_FLAG_USE_MAPPABLE
NO_OFFSET = 2**64 - 1

# struct virgl_renderer_capset_venus: wire format 1, Vulkan 1.4, protocol
# versions, blob id 0, no extension mask, wait syncs, multiple timelines.
CAPSET = struct.pack("<40I", 1, 1 << 22 | 4 << 12, 1, 3, 1, *[0] * 32, 1, 1, 0)


def log(*args):
    print("dummy-host:", *args, flush=True)


def recv(sock, size):
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return bytes(data)


def send(sock, kind, payload=b"", ctx=0, ring=0, seq=0):
    sock.sendall(MSG.pack(TYPES[kind], len(payload), ctx, ring, seq) + payload)


def connect():
    """Retries until wulkand listens: until then the connection closes at once."""
    while True:
        sock = socket.socket(socket.AF_UNIX)
        try:
            sock.connect(SOCK)
            return sock, recv(sock, MSG.size + HELLO.size)
        except (OSError, EOFError):
            sock.close()
            time.sleep(0.5)


def written(pool, blobs, ctx):
    for res, (owner, offset, size) in blobs.items():
        if owner == ctx:
            count = size - pool[offset : offset + size].count(0)
            log(f"context {ctx}: guest wrote {count} non-zero bytes into resource {res}")


def serve(sock, pool):
    blobs = {}  # resource to (context, pool offset, size)
    used = 0
    while True:
        kind, length, ctx, ring, seq = MSG.unpack(recv(sock, MSG.size))
        payload = recv(sock, length)
        log(f"{NAMES.get(kind, kind)} ctx={ctx} ring={ring} seq={seq} len={length}")
        if kind == TYPES["CTX_CREATE"]:
            log(f"context {ctx} is {payload.decode(errors='replace')}")
        elif kind == TYPES["CTX_DESTROY"]:
            written(pool, blobs, ctx)
        elif kind == TYPES["SUBMIT"] and seq:
            send(sock, "FENCE", ctx=ctx, ring=ring, seq=seq)
        elif kind == TYPES["BLOB_CREATE"]:
            res, flags, _, size = BLOB_CREATE.unpack_from(payload)
            error, offset = 0, NO_OFFSET
            if flags & MAPPABLE:
                if used + size > len(pool):  # shortcut: memory is never freed
                    error = -12  # ENOMEM
                else:
                    offset, used = used, used + size
                    blobs[res] = (ctx, offset, size)
            send(sock, "BLOB_CREATED", BLOB_CREATED.pack(error, 0, offset), ctx=ctx, seq=seq)


def main():
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} POOL_DIR")
    sock, data = connect()
    kind, length, *_ = MSG.unpack_from(data)
    version, _, pool_size, section = HELLO.unpack_from(data, MSG.size)
    if kind != TYPES["HELLO"] or length != HELLO.size or version != 1:
        sys.exit("dummy-host: bad hello")
    # The section is "WSL\<vm>\wslg\<file>"; the file is in the shared directory.
    section = section.split(b"\0")[0].decode()
    log(f"HELLO pool of {pool_size >> 20} MiB, section {section}")
    path = os.path.join(sys.argv[1], os.path.basename(section.replace("\\", "/")))
    with open(path, "r+b") as file, mmap.mmap(file.fileno(), pool_size) as pool:
        send(sock, "CAPSET", CAPSET)
        try:
            serve(sock, pool)
        except (EOFError, ConnectionError):
            log("connection closed")
        finally:
            os.unlink(path)  # wulkand makes a new pool for each connection


if __name__ == "__main__":
    main()
