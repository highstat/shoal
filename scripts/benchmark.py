#!/usr/bin/env python3
"""Benchmark a full private torrent on loopback. Requires Python libtorrent bindings."""
import argparse
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import socket
import statistics
import struct
import subprocess
import tempfile
from threading import Thread
import time
from urllib.parse import parse_qs, urlsplit
from urllib.request import Request, urlopen

import libtorrent as lt


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").digest()


def wait_for(check, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(0.025)
    raise TimeoutError("Timed out waiting for client")


def shoal_run(binary, torrent, run, download):
    result = subprocess.run([binary, torrent, "--benchmark", "--loopback", "--dir", download,
                             "--state", run / "state", "--seconds", "120"],
                            capture_output=True, text=True, timeout=140)
    ready = re.search(r"ready_seconds=([\d.]+)", result.stdout)
    if result.returncode or not ready:
        raise RuntimeError(result.stdout + result.stderr)
    return float(ready.group(1))


def aria_run(binary, torrent, run, download):
    # Submit to a running session, as for Shoal. Each run has a fresh download directory.
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    secret = os.urandom(24).hex()
    def rpc(method, *params):
        body = json.dumps(dict(jsonrpc="2.0", id=1, method="aria2." + method,
                               params=["token:" + secret, *params])).encode()
        with urlopen(Request(f"http://127.0.0.1:{port}/jsonrpc", data=body), timeout=2) as response:
            return json.load(response)["result"]

    def running():
        try:
            return rpc("getVersion")
        except OSError:
            return False

    with (run / "aria.log").open("w") as log, subprocess.Popen(
        [binary, "--no-conf", "--enable-rpc", "--rpc-listen-all=false", f"--rpc-listen-port={port}",
         f"--rpc-secret={secret}", "--disable-ipv6", "--enable-dht=false", "--enable-peer-exchange=false",
         "--bt-enable-lpd=false", "--seed-time=0", "--dir=" + str(download)], stdout=log, stderr=log
    ) as proc:
        try:
            wait_for(running, 8)
            encoded = base64.b64encode(torrent.read_bytes()).decode()
            start = time.monotonic()
            gid = rpc("addTorrent", encoded)
            def ready():
                state = rpc("tellStatus", gid)
                if state["status"] in ("error", "removed"):
                    raise RuntimeError(str(state))
                return state["status"] == "complete"
            wait_for(ready, 120)
            with (download / "payload.bin").open("rb"):
                return time.monotonic() - start
        finally:
            proc.terminate()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("shoal", type=Path)
    parser.add_argument("--aria2", type=Path)
    parser.add_argument("--baseline", type=Path, help="Previous Shoal CLI with benchmark support")
    parser.add_argument("--seed-transport", choices=["both", "tcp", "utp"], default="both")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--mib", type=int, default=128)
    args = parser.parse_args()
    if min(args.runs, args.mib) < 1:
        parser.error("runs and MiB must be positive")
    if args.aria2 and args.seed_transport == "utp":
        parser.error("aria2 requires TCP")
    with tempfile.TemporaryDirectory(prefix="shoal-bench-") as temp:
        root = Path(temp)
        source = root / "payload.bin"
        with source.open("wb") as f:
            for _ in range(args.mib):
                f.write(os.urandom(1024 * 1024))
        expected = digest(source)
        seed = lt.session(dict(listen_interfaces="127.0.0.1:0", enable_dht=False,
                               enable_lsd=False, enable_natpmp=False, enable_upnp=False,
                               enable_incoming_tcp=args.seed_transport != "utp",
                               enable_incoming_utp=args.seed_transport != "tcp"))
        peer = socket.inet_aton("127.0.0.1") + struct.pack("!H", seed.listen_port())
        class Tracker(BaseHTTPRequestHandler):
            def do_GET(self):
                params = parse_qs(urlsplit(self.path).query)
                peers = b"" if params.get("left") == ["0"] else peer
                data = lt.bencode({b"interval": 60, b"peers": peers})
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            def log_message(self, *_):
                pass
        with ThreadingHTTPServer(("127.0.0.1", 0), Tracker) as tracker:
            Thread(target=tracker.serve_forever, daemon=True).start()
            fs = lt.file_storage()
            fs.add_file(source.name, source.stat().st_size)
            meta = lt.create_torrent(fs, 256 * 1024, lt.create_torrent.v1_only)
            meta.set_priv(True)
            meta.add_tracker(f"http://127.0.0.1:{tracker.server_port}/announce")
            lt.set_piece_hashes(meta, str(root))
            torrent = root / "benchmark.torrent"
            torrent.write_bytes(lt.bencode(meta.generate()))
            h = seed.add_torrent(dict(ti=lt.torrent_info(str(torrent)), save_path=str(root)))
            wait_for(lambda: h.status().is_seeding, 30)
            clients = [("Shoal", shoal_run, args.shoal)]
            if args.baseline:
                clients.append(("Shoal baseline", shoal_run, args.baseline))
            if args.aria2:
                clients.append(("aria2", aria_run, args.aria2))
            samples = {name: [] for name, _, _ in clients}
            for n in range(args.runs):
                for name, runner, binary in clients[::1 if n % 2 == 0 else -1]:
                    with tempfile.TemporaryDirectory(dir=root) as work:
                        run = Path(work)
                        download = run / "data"
                        download.mkdir()
                        seconds = runner(binary.resolve(), torrent, run, download)
                        if digest(download / source.name) != expected:
                            raise RuntimeError("Downloaded SHA-256 mismatch")
                        samples[name].append(seconds)
                        print(f"{name} run {n+1}: {seconds:.3f} s (SHA-256 verified)", flush=True)
            for name, times in samples.items():
                median = statistics.median(times)
                print(f"{name}: median {median:.3f} s, {args.mib / median:.2f} MiB/s", flush=True)
            tracker.shutdown()


if __name__ == "__main__":
    main()
