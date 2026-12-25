#!/usr/bin/env python3
"""Loopback SSH fixture for ShellPerformanceTests: a real sshd behind a delay proxy.

    fixtures/shell-bench/serve.py --dir tmp/shell-bench --rtt-ms 0 100

Every process binds to 127.0.0.1 on a free port. Keys are created for this run
only. `<dir>/config.json` tells the test where to connect. Stop with Ctrl-C.

The proxy models one network path for each round-trip time: data takes RTT/2 in
each direction, and the TCP handshake costs one RTT before the server can see
the first byte.
"""
import argparse
import asyncio
import getpass
import json
import pathlib
import shutil
import signal
import socket
import subprocess
import time

SHELL = """#!/bin/bash
# Stands in for a login shell, so the numbers exclude the user's shell startup.
printf 'SHH-READY$ '
while read -r command size; do
  case "$command" in
    flood) head -c "$size" '{log}'; printf '\\033[0m\\r\\nSHH-END-%s$ ' "$size" ;;
    exit) exit 0 ;;
  esac
done
"""


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def make_key(path):
    path.unlink(missing_ok=True)
    pathlib.Path(f"{path}.pub").unlink(missing_ok=True)
    subprocess.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "shell-bench", "-f", path],
        check=True,
    )


def record_log(path, size):
    """A real coloured terminal log: this repository's own history as a patch."""
    git = subprocess.Popen(
        ["git", "log", "-p", "--stat", "--color=always"], stdout=subprocess.PIPE
    )
    data = git.stdout.read(size)
    git.kill()
    git.wait()
    while len(data) < size:
        data += data[: size - len(data)]
    path.write_bytes(data)


def link(rtt, upstream_port):
    """Returns a connection handler for a link with a fixed round-trip time."""

    async def pump(source, sink):
        queue = asyncio.Queue(maxsize=4096)

        async def deliver():
            while item := await queue.get():
                due, data = item
                if (wait := due - time.monotonic()) > 0:
                    await asyncio.sleep(wait)
                sink.write(data)
                await sink.drain()
            sink.close()

        task = asyncio.create_task(deliver())
        try:
            while data := await source.read(1 << 16):
                await queue.put((time.monotonic() + rtt / 2, data))
        except ConnectionError:
            pass
        await queue.put(None)
        await asyncio.gather(task, return_exceptions=True)

    async def handle(reader, writer):
        await asyncio.sleep(rtt * 1.5)
        up_reader, up_writer = await asyncio.open_connection("127.0.0.1", upstream_port)
        await asyncio.gather(
            pump(reader, up_writer), pump(up_reader, writer), return_exceptions=True
        )

    return handle


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=pathlib.Path, required=True)
    parser.add_argument("--rtt-ms", type=int, nargs="+", default=[0, 100])
    parser.add_argument("--log-mb", type=int, default=50)
    args = parser.parse_args()
    root = args.dir.resolve()
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    root.chmod(0o700)

    make_key(root / "host_key")
    make_key(root / "client_key")
    shutil.copy(root / "client_key.pub", root / "authorized_keys")
    record_log(root / "terminal.log", args.log_mb << 20)
    shell = root / "shell.sh"
    shell.write_text(SHELL.replace("{log}", str(root / "terminal.log")))
    shell.chmod(0o700)

    sshd_port = free_port()
    (root / "sshd_config").write_text(
        f"""ListenAddress 127.0.0.1
Port {sshd_port}
HostKey {root / 'host_key'}
AuthorizedKeysFile {root / 'authorized_keys'}
PidFile none
UsePAM no
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UseDNS no
PrintMotd no
PrintLastLog no
MaxStartups 100
SetEnv ZDOTDIR={root}
ForceCommand exec {shell}
"""
    )
    sshd = subprocess.Popen(
        ["/usr/sbin/sshd", "-D", "-e", "-f", root / "sshd_config"],
        stderr=(root / "sshd.log").open("w"),
    )
    servers, ports = [], {}
    try:
        for rtt in args.rtt_ms:
            server = await asyncio.start_server(link(rtt / 1000, sshd_port), "127.0.0.1", 0)
            servers.append(server)
            ports[str(rtt)] = server.sockets[0].getsockname()[1]
        (root / "config.json").write_text(
            json.dumps(
                {
                    "username": getpass.getuser(),
                    "ports": ports,
                    "hostKey": (root / "host_key.pub").read_text(),
                    "clientKey": (root / "client_key").read_text(),
                }
            )
        )
        print(f"ready: {root / 'config.json'} {ports}", flush=True)
        stop = asyncio.Event()
        for sig in (signal.SIGINT, signal.SIGTERM):
            asyncio.get_running_loop().add_signal_handler(sig, stop.set)
        await stop.wait()
    finally:
        sshd.terminate()
        sshd.wait()


asyncio.run(main())
