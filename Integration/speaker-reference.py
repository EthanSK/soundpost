#!/usr/bin/env python3
"""Send known playback to apps that filter it from a microphone.

Choose an external script or app as the playback source in Soundpost. Start this
yourself, then pipe live stereo sound into it as raw 32-bit float samples:

    your-capture-command | python3 speaker-reference.py --rate 48000

The samples are little-endian and interleaved: left, right, left, right. Send
them as they play, including silence. A recording read faster than real time is
refused. If this stops, the filtering app returns to its own Mac playback.

Soundpost never starts this script. Only your macOS account can connect. Apps
connect while they are filtering and send nothing back. Nothing is saved.

Each 10 ms block has a 24-byte little-endian header, then its samples:

    4 bytes   "SPR1"
    uint32    frames, 1 to 4096 and at most 100 ms
    float64   sample rate, 8000 to 384000
    float64   CLOCK_UPTIME_RAW seconds when the last frame played
"""

import argparse
import contextlib
import os
import select
import signal
import socket
import stat
import struct
import sys
import time

DEFAULT = "~/Library/Application Support/LumaBeat/speaker-reference.sock"
HEADER = struct.Struct("<4sIdd")
FRAME = 8  # two 32-bit floats
APP_LIMIT = 8


def listen(path):
    folder = os.path.dirname(path)
    os.makedirs(folder, mode=0o700, exist_ok=True)
    info = os.lstat(folder)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
        sys.exit("The socket folder must belong to you, and only you may write to it.")
    with contextlib.suppress(FileNotFoundError):
        old = os.lstat(path)
        if not stat.S_ISSOCK(old.st_mode) or old.st_uid != os.geteuid():
            sys.exit("Something else is using the socket path.")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
            if probe.connect_ex(path) == 0:
                sys.exit("Another playback script is already running.")
        os.unlink(path)
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    previous = os.umask(0o177)
    try:
        server.bind(path)
    finally:
        os.umask(previous)
    server.listen(APP_LIMIT)
    server.setblocking(False)
    return server


def accept(server, apps):
    try:
        app, _ = server.accept()
    except OSError:
        return
    if len(apps) == APP_LIMIT:
        app.close()
        return
    app.setblocking(False)
    app.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
    apps.append(app)


def deliver(app, block):
    """Live sound cannot wait for a slow app. Close it and let it reconnect."""
    try:
        if app.send(block) == len(block):
            return True
    except OSError:
        pass
    app.close()
    return False


def send(server, source, rate):
    frames = int(rate / 100)
    apps = []
    pending = bytearray()
    last = 0.0
    while True:
        ready, _, _ = select.select([server, source], [], [])
        if server in ready:
            accept(server, apps)
        if source not in ready:
            continue
        data = os.read(source, 65536)
        if not data:
            return
        now = time.clock_gettime(time.CLOCK_UPTIME_RAW)
        pending += data
        whole = len(pending) // FRAME
        sent = 0
        while sent < whole:
            count = min(frames, whole - sent)
            end = sent + count
            # The newest frame arrived now. Earlier blocks finished before it.
            played = max(last + 1e-6, now - (whole - end) / rate)
            header = HEADER.pack(b"SPR1", count, rate, played)
            block = header + pending[sent * FRAME : end * FRAME]
            apps = [app for app in apps if deliver(app, block)]
            last = played
            sent = end
        del pending[: whole * FRAME]


def main():
    parser = argparse.ArgumentParser(
        description="Send live stereo playback to apps that filter it from a microphone."
    )
    parser.add_argument("--rate", type=float, default=48000, help="samples per second")
    parser.add_argument("--socket", default=DEFAULT, help="for testing")
    options = parser.parse_args()
    if not 8000 <= options.rate <= 384000:
        parser.error("--rate must be from 8000 to 384000")
    path = os.path.abspath(os.path.expanduser(options.socket))
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    server = listen(path)
    try:
        send(server, sys.stdin.fileno(), options.rate)
    except KeyboardInterrupt:
        pass
    finally:
        server.close()
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path)


if __name__ == "__main__":
    main()
