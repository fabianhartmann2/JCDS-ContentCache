"""Exercise the Swift executables with test upstreams or check a pilot gateway."""

from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import base64
import fcntl
import hashlib
from http.client import HTTPConnection, HTTPSConnection, IncompleteRead, RemoteDisconnected
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from urllib.parse import parse_qs, quote, unquote, urlsplit


GOOD = bytes(range(256)) * 1024
CORRUPT = b"x" * len(GOOD)
FIRST_BLOCK = 64 * 1024
TIMEOUT = 12


@contextmanager
def upstream_server():
    counts = Counter()
    lock = threading.Lock()
    continue_good = threading.Event()
    continue_bad = threading.Event()
    continue_cold = threading.Event()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            with lock:
                counts[self.path] += 1
                attempt = counts[self.path]
            if self.path not in ("/good", "/bad", "/short", "/cold", "/warm", "/next", "/extra"):
                self.send_error(404)
                return
            assert self.headers.get("Range") is None
            corrupt = self.path == "/bad" and attempt == 1
            data = CORRUPT if corrupt else GOOD[:-1] if self.path == "/short" else GOOD
            gate = {
                "/good": continue_good, "/cold": continue_cold,
            }.get(self.path, continue_bad if corrupt else None)
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data[:FIRST_BLOCK])
                self.wfile.flush()
                if gate is None or gate.wait(TIMEOUT):
                    self.wfile.write(data[FIRST_BLOCK:])
            except (BrokenPipeError, ConnectionResetError):
                # The gateway failure and cleanup paths may close a paused request.
                pass

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server.server_address[1], counts, continue_good, continue_bad, continue_cold
        finally:
            continue_good.set()
            continue_bad.set()
            continue_cold.set()
            server.shutdown()
            thread.join()


@contextmanager
def daemon(binary, manifest, root, mode="--fixture-cache", extra_env=None, extra_args=()):
    log = root / (binary.name + ".log")
    with log.open("w+") as stderr:
        proc = subprocess.Popen(
            [str(binary), mode, str(manifest), *extra_args],
            stdout=subprocess.PIPE,
            stderr=stderr,
            env={**os.environ, **(extra_env or {})},
            text=True,
        )
        try:
            readable, _, _ = select.select([proc.stdout], [], [], TIMEOUT)
            line = proc.stdout.readline().strip() if readable else ""
            if not line.startswith("READY "):
                stderr.seek(0)
                raise RuntimeError(f"{binary.name} startup failed: {line} {stderr.read()}")
            yield line
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)
            proc.stdout.close()


def helper_metrics(cache):
    class HelperConnection(HTTPConnection):
        def connect(self):
            self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.sock.settimeout(self.timeout)
            self.sock.connect(str(cache / "control.sock"))

    connection = HelperConnection("localhost", timeout=2)
    try:
        connection.request("GET", "/status")
        with connection.getresponse() as response:
            assert response.status == 200
            return json.load(response)
    finally:
        connection.close()


def assert_metrics_endpoint(port):
    with request(port, "GET", "/metrics") as response:
        assert response.status == 200
        assert response.getheader("Cache-Control") == "no-store"
        event = response.getheader("X-JCDS-Metrics-Event-ID")
        body = response.read()
        report = json.loads(body)
        assert report["schema_version"] == 1 and report["event_id"] == event
        assert report["traffic"]["status_2xx"] >= 0
    with request(port, "GET", "/health/metrics") as alias:
        assert alias.status == 200 and alias.read() == body
        assert alias.getheader("X-JCDS-Metrics-Event-ID") == event
    with request(port, "HEAD", "/metrics") as head:
        assert head.status == 200 and head.read() == b""
        assert head.getheader("X-JCDS-Metrics-Event-ID") == event
        assert int(head.getheader("Content-Length")) == len(body)


@contextmanager
def request(port, method, uri, headers=None, tls=None, host="127.0.0.1"):
    conn = (HTTPSConnection(host, port, timeout=TIMEOUT, context=tls)
            if tls is not None else HTTPConnection(host, port, timeout=TIMEOUT))
    try:
        conn.request(method, uri, headers=headers or {})
        with conn.getresponse() as response:
            yield response
    finally:
        conn.close()


def range_request(port, started):
    conn = HTTPConnection("127.0.0.1", port, timeout=TIMEOUT)
    try:
        conn.request("GET", "/packages/Example%20File.pkg", headers={"Range": "bytes=5-9"})
        started.set()
        with conn.getresponse() as response:
            return response.status, response.getheader("Content-Range"), response.read()
    finally:
        conn.close()


def exercise_pair(port, counts, continue_good, cache):
    lower = "/packages/Example%20File.pkg"
    upper = "/Packages/Example%20File.pkg"
    with request(port, "HEAD", lower) as missing:
        assert missing.status == 503 and not counts
    with request(port, "GET", upper) as leader, request(port, "GET", lower) as follower:
        assert leader.status == follower.status == 200
        assert leader.getheader("X-Package-Source") == "JCDS"
        assert follower.getheader("X-Package-Source") == "INFLIGHT"
        first = 8192
        assert leader.read(first) == follower.read(first) == GOOD[:first]
        assert helper_metrics(cache)["activeDownloads"] == 1
        assert list((cache / "packages").iterdir()) == []
        assert len(list((cache / "temp").glob("*.part"))) == 1
        with request(port, "HEAD", lower) as pending_head:
            assert pending_head.status == 503
        with request(port, "GET", lower) as disconnecting:
            assert disconnecting.getheader("X-Package-Source") == "INFLIGHT"
            assert disconnecting.read(first) == GOOD[:first]
        with ThreadPoolExecutor(max_workers=1) as pool:
            started = threading.Event()
            ranged = pool.submit(range_request, port, started)
            try:
                assert started.wait(TIMEOUT)
                try:
                    ranged.result(timeout=0.2)
                except TimeoutError:
                    pass
                else:
                    raise AssertionError("A Range response began before publication.")
                assert counts["/good"] == 1
            finally:
                continue_good.set()
            assert ranged.result(TIMEOUT) == (206, f"bytes 5-9/{len(GOOD)}", GOOD[5:10])
        assert leader.read() == follower.read() == GOOD[first:]
    [published] = list((cache / "packages").iterdir())
    assert published.read_bytes() == GOOD
    assert list((cache / "temp").iterdir()) == []
    deadline = time.monotonic() + TIMEOUT
    while helper_metrics(cache)["activeDownloads"] != 0:
        assert time.monotonic() < deadline, "The helper left a completed JCDS download active."
        time.sleep(0.05)
    with request(port, "HEAD", lower) as cached_head:
        assert cached_head.status == 200
        assert cached_head.getheader("Content-Length") == str(len(GOOD))
        assert cached_head.getheader("X-Package-Source") == "LOCAL"
        assert cached_head.read() == b""
    with request(port, "GET", lower, {"Range": "bytes=-8"}) as suffix:
        assert suffix.status == 206 and suffix.read() == GOOD[-8:]
    assert counts["/good"] == 1
    print("Shared GET streamed to both clients; one upstream fill; Range served from published file.")


def exercise_bad_digest(port, counts, continue_bad, cache):
    with request(port, "GET", "/packages/Invalid.pkg") as response:
        assert response.status == 200
        assert response.read(4096) == CORRUPT[:4096]
        continue_bad.set()
        try:
            response.read()
        except IncompleteRead as error:
            assert len(error.partial) < len(GOOD) - 4096
        else:
            raise AssertionError("A client accepted the complete body with the wrong SHA3-512.")
    assert len(list((cache / "packages").iterdir())) == 1
    assert list((cache / "temp").iterdir()) == []
    with request(port, "GET", "/packages/Invalid.pkg") as retry:
        assert retry.status == 200 and retry.read() == GOOD
    assert counts["/bad"] == 2
    print("Corrupt transfer truncated and discarded; subsequent verified download succeeded.")


def exercise_streaming(binary_dir):
    with tempfile.TemporaryDirectory(prefix="jcds-fixture.", dir="/private/tmp") as work:
        root = Path(work)
        cache = root / "cache"
        with upstream_server() as (upstream, counts, continue_good, continue_bad, continue_cold):
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps({
                "cacheRoot": str(cache), "listenPort": 0,
                "cachePolicy": {"minimumFreeBytes": 0},
                "packages": [
                    {
                        "name": name, "length": len(GOOD), "sha3": hashlib.sha3_512(GOOD).hexdigest(),
                        "upstream": f"http://127.0.0.1:{upstream}/{route}",
                    }
                    for name, route in [
                        ("Example File.pkg", "good"), ("Invalid.pkg", "bad"), ("Short.pkg", "short"),
                        ("Cold.pkg", "cold"),
                    ]
                ],
            }))
            helper = binary_dir / "JCDSCacheHelper"
            gateway = binary_dir / "JCDSCacheGateway"
            with ExitStack() as running_helper, ExitStack() as running_gateway:
                gateway_ready = running_gateway.enter_context(daemon(gateway, manifest, root))
                running_helper.enter_context(daemon(helper, manifest, root))
                port = int(gateway_ready.split()[-1])
                exercise_pair(port, counts, continue_good, cache)
                exercise_bad_digest(port, counts, continue_bad, cache)
                with request(port, "GET", "/packages/Short.pkg") as mismatch:
                    assert mismatch.status == 502
                assert counts["/short"] == 1
                assert len(list((cache / "packages").iterdir())) == 2
                assert list((cache / "temp").iterdir()) == []
                with request(port, "GET", "/packages/..%2FExample.pkg") as invalid:
                    assert invalid.status == 400
                with request(port, "GET", "/packages/Example%20File.pkg", {"Range": "bytes=999999-"}) as invalid:
                    assert invalid.status == 416
                first_session = uuid.UUID(helper_metrics(cache)["sessionID"])
                running_helper.close()
                with request(port, "GET", "/packages/Example%20File.pkg") as offline_hit:
                    assert offline_hit.status == 200 and offline_hit.read() == GOOD
                with request(port, "GET", "/packages/Cold.pkg") as offline_miss:
                    assert offline_miss.status == 503
                assert not counts["/cold"]
                stale = cache / "temp" / (str(uuid.uuid4()).upper() + ".part")
                stale.write_bytes(b"abandoned")
                with daemon(helper, manifest, root):
                    assert not stale.exists()
                    restarted = helper_metrics(cache)
                    assert uuid.UUID(restarted["sessionID"]) != first_session
                    assert restarted["completed"] == restarted["failed"] == 0
                    with request(port, "GET", "/packages/Cold.pkg") as recovered:
                        assert recovered.status == 200 and recovered.read(4096) == GOOD[:4096]
                        running_gateway.close()
                    try:
                        new_gateway = running_gateway.enter_context(daemon(gateway, manifest, root))
                        new_port = int(new_gateway.split()[-1])
                        with request(new_port, "GET", "/packages/Cold.pkg") as reattached:
                            assert reattached.getheader("X-Package-Source") == "INFLIGHT"
                            assert reattached.read(4096) == GOOD[:4096]
                            assert counts["/cold"] == 1
                            continue_cold.set()
                            assert reattached.read() == GOOD[4096:]
                    finally:
                        continue_cold.set()
                assert counts["/cold"] == 1
                print("Local hits survived helper outage; restart cleaned abandoned part and recovered misses.")
                print("Gateway restart rejoined the same running helper transfer.")
                print("Helper restart changed the metrics session ID and reset its cumulative counters.")


def exercise_operations(binary_dir):
    with tempfile.TemporaryDirectory(prefix="jcds-ops.", dir="/private/tmp") as work, upstream_server() as upstream:
        root = Path(work)
        upstream_port, counts, release_first, _, release_timeout = upstream
        manifest = root / "manifest.json"
        digest = hashlib.sha3_512(GOOD).hexdigest()
        packages = [("A", "good"), ("B", "warm"), ("C", "next"), ("D", "extra"), ("Gate", "cold")]
        config = {
            "cacheRoot": str(root / "queue"), "listenPort": 0,
            "cachePolicy": {"minimumFreeBytes": 0, "maxConcurrentFills": 1, "fillQueueTimeoutSeconds": 2,
                            "fillQueueMaxLength": 2},
            "packages": [{"name": name + ".pkg", "length": len(GOOD), "sha3": digest,
                          "upstream": f"http://127.0.0.1:{upstream_port}/{route}"} for name, route in packages],
        }
        helper = binary_dir / "JCDSCacheHelper"
        gateway = binary_dir / "JCDSCacheGateway"

        def fetch(port, name):
            with request(port, "GET", f"/packages/{name}.pkg") as response:
                return response.status, response.read()

        def wait_for_queue(count):
            deadline = time.monotonic() + 1
            while time.monotonic() < deadline:
                if helper_metrics(root / "queue")["queued"] == count:
                    return
                time.sleep(0.01)
            raise AssertionError(f"Expected {count} queued packages.")

        manifest.write_text(json.dumps(config))
        with daemon(gateway, manifest, root) as ready:
            port = int(ready.split()[-1])
            with request(port, "GET", "/health") as health, request(port, "GET", "/ready") as startup:
                assert health.status == 200 and json.load(health) == {"healthy": True}
                assert startup.status == 503 and json.load(startup) == {"ready": False}
            with daemon(helper, manifest, root), ThreadPoolExecutor(max_workers=4) as pool:
                with request(port, "GET", "/ready") as response:
                    assert response.status == 200 and json.load(response)["ready"]
                with request(port, "GET", "/packages/A.pkg") as first:
                    assert first.read(4096) == GOOD[:4096]
                    b = pool.submit(fetch, port, "B")
                    wait_for_queue(1)
                    c = pool.submit(fetch, port, "C")
                    wait_for_queue(2)
                    assert not counts["/warm"] and not counts["/next"]
                    assert fetch(port, "D") == (503, b"")
                    release_first.set()
                    assert first.read() == GOOD[4096:]
                    assert b.result(TIMEOUT) == c.result(TIMEOUT) == (200, GOOD)
                    assert list(counts)[:3] == ["/good", "/warm", "/next"]
                with request(port, "GET", "/packages/Gate.pkg") as gate:
                    assert gate.read(4096) == GOOD[:4096]
                    stalled = pool.submit(fetch, port, "D")
                    wait_for_queue(1)
                    assert stalled.result(5) == (503, b"") and not counts["/extra"]
                    release_timeout.set()
                    assert gate.read() == GOOD[4096:]
                assert_metrics_endpoint(port)
                stats = helper_metrics(root / "queue")
                assert stats["queuePeak"] == 2 and stats["queueRejections"] == 1 and stats["queueTimeouts"] == 1
                assert stats["queueAdmissions"] == 2 and stats["queueWaitMilliseconds"] > 0
            with request(port, "GET", "/ready") as response:
                assert response.status == 503 and not json.load(response)["ready"]
            assert fetch(port, "A") == (200, GOOD)

        quota = root / "quota"
        config["cacheRoot"] = str(quota)
        config["cachePolicy"] = {"minimumFreeBytes": 0, "maximumCacheBytes": 2 * len(GOOD)}
        config["packages"].append({"name": "Large.pkg", "length": 3 * len(GOOD), "sha3": digest,
                                   "upstream": f"http://127.0.0.1:{upstream_port}/extra"})
        manifest.write_text(json.dumps(config))
        with daemon(helper, manifest, root), daemon(gateway, manifest, root) as ready:
            port = int(ready.split()[-1])
            assert fetch(port, "A") == fetch(port, "B") == fetch(port, "A") == (200, GOOD)
            assert fetch(port, "Large") == (507, b"") and not counts["/extra"]
            assert fetch(port, "C") == (200, GOOD)
            with request(port, "HEAD", "/packages/B.pkg") as evicted:
                assert evicted.status == 503
            with ExitStack() as files:
                for path in (quota / "packages").glob("*.pkg"):
                    file = files.enter_context(path.open("rb"))
                    fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
                assert fetch(port, "D") == (507, b"") and not counts["/extra"]
                assert fetch(port, "A") == fetch(port, "C") == (200, GOOD)
            stats = helper_metrics(quota)
            assert stats["storageRejections"] == 2
            assert stats["cleanup"]["removedFilesTotal"] == 1 and stats["cleanup"]["removedBytesTotal"] == len(GOOD)

        config["cacheRoot"] = str(root / "active")
        config["cachePolicy"]["maximumCacheBytes"] = len(GOOD)
        manifest.write_text(json.dumps(config))
        release_first.clear()
        with daemon(helper, manifest, root), daemon(gateway, manifest, root) as ready:
            port = int(ready.split()[-1])
            with request(port, "GET", "/packages/A.pkg") as active:
                assert active.read(4096) == GOOD[:4096]
                assert fetch(port, "B") == (507, b"")
                assert helper_metrics(root / "active")["active"] == 1
                release_first.set()
                assert active.read() == GOOD[4096:]
    print("FIFO admission, queue timeout, storage protection, LRU eviction and monitoring verified.")


@contextmanager
def jamf_server():
    counts = Counter()
    lock = threading.Lock()
    catalog_requested = threading.Event()
    release_catalog = threading.Event()
    release_first_object = threading.Event()
    client_id = "synthetic client +&"
    secret = "fixture-secret /?&+ü"
    digest = hashlib.sha3_512(GOOD).hexdigest()
    names = ["Jamf + Demo.pkg", "Second.pkg", "Blocked.pkg", "Redirect.pkg", "Absent.pkg", "Excluded.pkg"]
    catalog = [{"fileName": name, "length": len(GOOD), "sha3": digest} for name in names]
    catalog.append({"fileName": "Unrelated.dmg"})

    class Handler(BaseHTTPRequestHandler):
        def respond_json(self, status, payload):
            data = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_POST(self):
            assert self.path == "/api/v1/oauth/token"
            assert self.headers.get("Authorization") is None
            assert self.headers.get_content_type() == "application/x-www-form-urlencoded"
            form = self.rfile.read(int(self.headers["Content-Length"])).decode()
            assert parse_qs(form) == {
                "grant_type": ["client_credentials"], "client_id": [client_id], "client_secret": [secret],
            }
            with lock:
                counts["token"] += 1
                token = f"token-{counts['token']}"
            self.respond_json(200, {"access_token": token, "token_type": "Bearer", "expires_in": 59})

        def do_GET(self):
            parts = urlsplit(self.path)
            path = unquote(parts.path)
            prefix = "/api/v1/jcds/files"
            with lock:
                counts[path] += 1
            if path == prefix:
                assert not parts.query
                if self.headers.get("Authorization") == "Bearer token-1":
                    catalog_requested.set()
                    assert release_catalog.wait(TIMEOUT)
                    self.respond_json(401, {"error": "expired"})
                else:
                    assert self.headers.get("Authorization") == "Bearer token-2"
                    self.respond_json(200, catalog)
            elif path.startswith(prefix + "/"):
                assert self.headers.get("Authorization") == "Bearer token-2"
                assert not parts.query
                name = path[len(prefix) + 1:]
                port = self.server.server_address[1]
                if name == "Absent.pkg":
                    self.respond_json(404, {})
                    return
                if name == "Blocked.pkg":
                    host, route = "localhost", "unexpected"
                elif name == "Redirect.pkg":
                    self.send_response(307)
                    self.send_header("Location", f"http://127.0.0.1:{port}/unexpected")
                    self.end_headers()
                    return
                else:
                    assert name in names
                    host, route = "127.0.0.1", "first" if name == names[0] else "second"
                self.respond_json(200, {"uri": f"http://{host}:{port}/object/{route}?Signature=synthetic"})
            elif path.startswith("/object/"):
                assert self.headers.get("Authorization") is None
                assert self.headers.get("Range") is None
                assert parts.query == "Signature=synthetic"
                self.send_response(200)
                self.send_header("Content-Length", str(len(GOOD)))
                self.end_headers()
                self.wfile.write(GOOD[:FIRST_BLOCK])
                self.wfile.flush()
                if path == "/object/first":
                    assert release_first_object.wait(TIMEOUT)
                self.wfile.write(GOOD[FIRST_BLOCK:])
            else:
                self.respond_json(404, {})

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server.server_address[1], counts, client_id, secret, catalog_requested, release_catalog, release_first_object
        finally:
            release_catalog.set()
            release_first_object.set()
            server.shutdown()
            thread.join()


def download_jamf(port, received_first):
    with request(port, "GET", "/packages/Jamf%20%2B%20Demo.pkg") as response:
        assert response.status == 200
        first = response.read(4096)
        assert first == GOOD[:4096]
        received_first.set()
        return response.getheader("X-Package-Source"), first + response.read()


def exercise_jamf(binary_dir):
    with tempfile.TemporaryDirectory(prefix="jcds-jamf.", dir="/private/tmp") as work, jamf_server() as upstream:
        root = Path(work)
        upstream_port, counts, client_id, secret, requested, release_catalog, release_object = upstream
        config = root / "jamf.json"
        config.write_text(json.dumps({
            "cacheRoot": str(root / "cache"), "listenPort": 0,
            "cachePolicy": {"minimumFreeBytes": 0},
            "jamfBaseURL": f"http://127.0.0.1:{upstream_port}", "jamfClientID": client_id,
            "allowedDownloadHosts": ["127.0.0.1"],
            "allowedPackageNames": ["Jamf + Demo.pkg", "Second.pkg", "Blocked.pkg", "Redirect.pkg", "Absent.pkg", "Unknown.pkg"],
        }))
        helper = binary_dir / "JCDSCacheHelper"
        gateway = binary_dir / "JCDSCacheGateway"
        mode = "--fixture-jamf-cache"
        with daemon(helper, config, root, mode, {"JCDS_FIXTURE_SECRET": secret}), daemon(gateway, config, root, mode) as ready:
            port = int(ready.split()[-1])
            with ThreadPoolExecutor(max_workers=2) as pool:
                leader_ready, follower_ready = threading.Event(), threading.Event()
                leader = pool.submit(download_jamf, port, leader_ready)
                try:
                    assert requested.wait(TIMEOUT)
                    follower = pool.submit(download_jamf, port, follower_ready)
                    release_catalog.set()
                    assert leader_ready.wait(TIMEOUT) and follower_ready.wait(TIMEOUT)
                    assert counts["/object/first"] == 1
                    assert counts["/api/v1/jcds/files/Jamf + Demo.pkg"] == 1
                finally:
                    release_catalog.set()
                    release_object.set()
                assert sorted([leader.result(TIMEOUT), follower.result(TIMEOUT)]) == [("INFLIGHT", GOOD), ("JCDS", GOOD)]

            with request(port, "GET", "/packages/Second.pkg") as second:
                assert second.status == 200 and second.read() == GOOD
            for name, status in (("Blocked", 502), ("Redirect", 502), ("Absent", 404), ("Unknown", 404), ("Excluded", 404)):
                with request(port, "GET", f"/packages/{name}.pkg") as result:
                    assert result.status == status, (name, result.status)
            assert counts["token"] == 2 and counts["/api/v1/jcds/files"] == 2
            assert counts["/api/v1/jcds/files/Unknown.pkg"] == 0
            assert counts["/api/v1/jcds/files/Excluded.pkg"] == 0
            assert counts["/object/unexpected"] == counts["/unexpected"] == 0
            print("OAuth refreshed once on 401; catalog and token reused; signed URL stayed in the helper.")

        with daemon(gateway, config, root, mode) as ready:
            port = int(ready.split()[-1])
            with request(port, "GET", "/packages/Jamf%20%2B%20Demo.pkg") as persisted:
                assert persisted.getheader("X-Package-Source") == "LOCAL" and persisted.read() == GOOD
            with request(port, "HEAD", "/packages/Second.pkg") as persisted:
                assert persisted.status == 200 and persisted.getheader("Content-Length") == str(len(GOOD))
        assert counts["token"] == 2 and counts["/object/first"] == 1
        print("Jamf catalog cache posted verified objects; gateway restart served local hits with the helper offline.")


def exercise_live_jamf(binary_dir, environment, filename, expected_length):
    if not 0 < expected_length <= 1_048_576:
        raise ValueError("Choose a test package no larger than 1 MiB.")
    with tempfile.TemporaryDirectory(prefix="jcds-live.", dir="/private/tmp") as work:
        root = Path(work)
        cache = root / "cache"
        args = (str(cache), filename)
        mode = "--jamf-live-smoke"
        helper = binary_dir / "JCDSCacheHelper"
        gateway = binary_dir / "JCDSCacheGateway"
        route = "/packages/" + quote(filename, safe="")
        with daemon(gateway, environment, root, mode, extra_args=args) as ready:
            port = int(ready.split()[-1])
            with daemon(helper, environment, root, mode, extra_args=args):
                with request(port, "GET", "/packages/unselected-smoke-item.pkg") as excluded:
                    assert excluded.status == 404
                with request(port, "GET", route) as cold:
                    assert cold.status == 200, f"Cold download returned HTTP {cold.status}"
                    assert cold.getheader("X-Package-Source") == "JCDS"
                    assert cold.getheader("Content-Length") == str(expected_length)
                    data = cold.read(expected_length + 1)
                    assert len(data) == expected_length
                    digest = hashlib.sha3_512(data).hexdigest()
                    assert cold.getheader("ETag") == f'"{digest}"'
                end = time.monotonic() + 2
                while not list((cache / "index").glob("*.json")) and time.monotonic() < end:
                    time.sleep(0.025)
                [index] = (cache / "index").glob("*.json")
                assert json.loads(index.read_text()) == {"name": filename, "length": expected_length, "sha3": digest}
                [cached] = (cache / "packages").glob("*.pkg")
                assert cached.read_bytes() == data
                assert not list((cache / "temp").iterdir())
                print(f"Live cold fill: HTTP 200 JCDS; {expected_length} bytes; SHA3-512 and publication verified.")

            with request(port, "GET", "/Packages/" + quote(filename, safe="")) as warm:
                assert warm.status == 200 and warm.getheader("X-Package-Source") == "LOCAL"
                assert warm.read(expected_length + 1) == data
            with request(port, "HEAD", route) as head:
                assert head.status == 200 and head.getheader("Content-Length") == str(expected_length)
                assert head.read() == b""
            last = min(expected_length - 1, 1023)
            with request(port, "GET", route, {"Range": f"bytes=0-{last}"}) as ranged:
                assert ranged.status == 206 and ranged.getheader("X-Package-Source") == "LOCAL"
                assert ranged.getheader("Content-Range") == f"bytes 0-{last}/{expected_length}"
                assert ranged.read() == data[:last + 1]
            print("Helper offline: byte-identical LOCAL hit, HEAD 200 and Range 206 verified.")
    print("Temporary cache and test processes removed.")


def make_tls_fixture(root):
    def openssl(*args):
        proc = subprocess.run(["openssl", *args], cwd=root, capture_output=True)
        if proc.returncode:
            raise RuntimeError(proc.stderr.decode(errors="replace"))
        return proc.stdout

    (root / "issuer.ext").write_text(
        "basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\n"
        "subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n"
    )
    (root / "gateway.ext").write_text(
        "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n"
        "extendedKeyUsage=serverAuth\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n"
        "subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n"
    )
    key_args = ("-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-sha256")
    unique = secrets.token_hex(6)
    openssl("req", "-x509", "-new", *key_args, "-days", "2", "-subj", f"/CN=JCDS test root {unique}",
            "-addext", "basicConstraints=critical,CA:TRUE,pathlen:1", "-addext", "keyUsage=critical,keyCertSign,cRLSign",
            "-keyout", "root.key", "-out", "root.pem")
    openssl("req", "-new", *key_args, "-subj", f"/CN=JCDS test issuer {unique}", "-keyout", "issuer.key", "-out", "issuer.csr")
    openssl("x509", "-req", "-in", "issuer.csr", "-CA", "root.pem", "-CAkey", "root.key", "-set_serial", "2",
            "-days", "2", "-sha256", "-extfile", "issuer.ext", "-out", "issuer.pem")
    openssl("req", "-new", *key_args, "-subj", f"/CN=JCDS test gateway {unique}", "-keyout", "gateway.key", "-out", "gateway.csr")
    openssl("x509", "-req", "-in", "gateway.csr", "-CA", "issuer.pem", "-CAkey", "issuer.key", "-set_serial", "3",
            "-days", "2", "-sha256", "-extfile", "gateway.ext", "-out", "gateway.pem")
    password = secrets.token_urlsafe(24)
    openssl("pkcs12", "-export", "-in", "gateway.pem", "-inkey", "gateway.key", "-out", "gateway.p12",
            "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1", "-passout", f"pass:{password}")
    fingerprint = hashlib.sha256(openssl("x509", "-in", "gateway.pem", "-outform", "DER")).hexdigest()
    chain = (root / "gateway.pem").read_bytes() + (root / "issuer.pem").read_bytes()
    return ({"certificateSHA256": fingerprint, "certificateBundlePEMBase64": base64.b64encode(chain).decode()}, password)


def tls_client_context(ca_file):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_verify_locations(cafile=ca_file)
    context.set_alpn_protocols(["http/1.1"])
    return context


def exercise_https_client(base_url, ca_file, filename, expected_length, expected_sha3, source):
    endpoint = urlsplit(base_url)
    if (endpoint.scheme != "https" or not endpoint.hostname or endpoint.username is not None
            or endpoint.path not in {"", "/"} or endpoint.query or endpoint.fragment):
        raise ValueError("Use the HTTPS origin of the pilot gateway.")
    if not 0 < expected_length <= 1_048_576:
        raise ValueError("Choose a test package no larger than 1 MiB.")
    if len(expected_sha3) != 128 or any(character not in "0123456789abcdef" for character in expected_sha3):
        raise ValueError("Provide the package's lowercase SHA3-512 from the catalog.")
    if source not in {"JCDS", "LOCAL"}:
        raise ValueError("Expected source must be JCDS or LOCAL.")

    context = tls_client_context(ca_file)
    port = endpoint.port if endpoint.port is not None else 443
    route = "/packages/" + quote(filename, safe="")
    first = min(10, expected_length - 1)
    last = min(19, expected_length - 1)
    range_length = last - first + 1
    checks = [("GET", {}, 200, expected_length)]
    if source == "LOCAL":
        checks.extend([
            ("HEAD", {}, 200, expected_length),
            ("GET", {"Range": f"bytes={first}-{last}"}, 206, range_length),
        ])

    data = b""
    for method, headers, status, length in checks:
        label = "Range" if headers else method
        with request(port, method, route, headers, tls=context, host=endpoint.hostname) as reply:
            if reply.status != status or reply.getheader("X-Package-Source") != source:
                raise ValueError(f"{label}: expected HTTP {status} from {source}; got HTTP {reply.status} "
                                 f"from {reply.getheader('X-Package-Source')}.")
            if reply.getheader("Content-Length") != str(length) or reply.getheader("ETag") != f'"{expected_sha3}"':
                raise ValueError(f"{label}: Content-Length or ETag differs from the catalog expectation.")
            body = reply.read(length + 1)
            if status == 206:
                if (reply.getheader("Content-Range") != f"bytes {first}-{last}/{expected_length}"
                        or body != data[first:last + 1]):
                    raise ValueError("Range: response does not match the verified package slice.")
            elif method == "HEAD":
                if body:
                    raise ValueError("HEAD: unexpected body.")
            else:
                if len(body) != expected_length or hashlib.sha3_512(body).hexdigest() != expected_sha3:
                    raise ValueError("GET: downloaded package length or SHA3-512 differs from the catalog.")
                data = body
        print(f"HTTPS {label}: HTTP {status} {source} verified.")


def exercise_tls(binary_dir):
    security = "/usr/bin/security"
    with tempfile.TemporaryDirectory(prefix="jcds-tls.", dir="/private/tmp") as work:
        root = Path(work)
        tls, password = make_tls_fixture(root)
        tls["requiredDNSNames"] = ["localhost"]
        keychain = root / "gateway.keychain-db"
        lists = [security, "list-keychains", "-d", "user"]
        original = subprocess.check_output(lists)
        gateway = (binary_dir / "JCDSCacheGateway").resolve()
        subprocess.run([security, "create-keychain", "-p", password, keychain], check=True, capture_output=True)
        try:
            subprocess.run([security, "unlock-keychain", "-p", password, keychain], check=True, capture_output=True)
            subprocess.run([security, "import", root / "gateway.p12", "-k", keychain, "-P", password, "-x", "-T", gateway],
                           check=True, capture_output=True)
            ca_file = root / "root.pem"
            context = tls_client_context(ca_file)
            with upstream_server() as (upstream, counts, continue_good, *other_gates):
                continue_good.set()
                manifest = root / "tls.json"
                manifest.write_text(json.dumps({
                    "cacheRoot": str(root / "cache"), "listenPort": 0, "tls": tls,
                    "cachePolicy": {"minimumFreeBytes": 0},
                    "packages": [{
                        "name": "Test.pkg", "length": len(GOOD), "sha3": hashlib.sha3_512(GOOD).hexdigest(),
                        "upstream": f"http://127.0.0.1:{upstream}/good",
                    }],
                }))
                with daemon(gateway, manifest, root, "--fixture-tls-cache", extra_args=(str(keychain),)) as ready:
                    port = int(ready.split()[-1])
                    with socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT) as sock:
                        with context.wrap_socket(sock, server_hostname="localhost") as secured:
                            assert secured.version() in {"TLSv1.2", "TLSv1.3"}
                            assert secured.selected_alpn_protocol() == "http/1.1"
                            assert hashlib.sha256(secured.getpeercert(binary_form=True)).hexdigest() == tls["certificateSHA256"]
                    for verifier, name in [(context, "wrong-name.invalid"), (ssl.create_default_context(), "localhost")]:
                        with socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT) as sock:
                            try:
                                with verifier.wrap_socket(sock, server_hostname=name):
                                    raise AssertionError("Invalid TLS trust or hostname was accepted.")
                            except ssl.SSLCertVerificationError:
                                pass
                    try:
                        with request(port, "GET", "/packages/Test.pkg"):
                            raise AssertionError("The TLS listener unexpectedly accepted plaintext.")
                    except (RemoteDisconnected, ConnectionResetError, BrokenPipeError):
                        pass
                    client = [sys.executable, str(Path(__file__).resolve()), "--https-client", f"https://localhost:{port}",
                              str(ca_file), "Test.pkg", str(len(GOOD)), hashlib.sha3_512(GOOD).hexdigest()]
                    with daemon(binary_dir / "JCDSCacheHelper", manifest, root):
                        probe = subprocess.check_output([
                            "/usr/bin/curl", "-fsS", "--noproxy", "*", "--cacert", str(ca_file),
                            "--connect-to", f"::127.0.0.1:{port}", "--max-time", "3", f"https://localhost:{port}/ready",
                        ])
                        assert json.loads(probe) == {"ready": True}
                        subprocess.run([*client, "JCDS"], check=True)
                        assert counts["/good"] == 1
                    subprocess.run([*client, "LOCAL"], check=True)
                block = json.loads(manifest.read_text())
                block["cacheRoot"] = str(root / "protected-cache")
                manifest.write_text(json.dumps(block))
                pair = f"{secrets.token_hex(12)}:{secrets.token_urlsafe(24)}"
                previous = f"{secrets.token_hex(12)}:{secrets.token_urlsafe(24)}"
                authorization = "Basic " + base64.b64encode(pair.encode()).decode()
                previous_authorization = "Basic " + base64.b64encode(previous.encode()).decode()
                tls_options = {"tls": context, "host": "localhost"}
                with daemon(binary_dir / "JCDSCacheHelper", manifest, root), daemon(
                    gateway, manifest, root, "--fixture-tls-cache",
                    extra_env={"JCDS_FIXTURE_DOWNLOAD_PAIR": pair, "JCDS_FIXTURE_DOWNLOAD_PREVIOUS_PAIR": previous},
                    extra_args=(str(keychain),),
                ) as ready:
                    port = int(ready.split()[-1])
                    for method, headers in [
                        ("GET", {}), ("HEAD", {}), ("GET", {"Range": "bytes=0-8"}),
                        ("GET", {"Authorization": "Basic wrong"}),
                    ]:
                        with request(port, method, "/Packages/Test.pkg", headers, **tls_options) as response:
                            assert response.status == 401
                            assert response.getheader("WWW-Authenticate") == 'Basic realm="JCDS Asset Cache"'
                            assert not response.read()
                    assert counts["/good"] == 1, "Rejected downloads contacted the origin."
                    for endpoint in ("/health", "/ready"):
                        with request(port, "GET", endpoint, **tls_options) as response:
                            assert response.status == 200
                    headers = {"Authorization": authorization}
                    with request(port, "GET", "/Packages/Test.pkg", {"Authorization": previous_authorization},
                                 **tls_options) as response:
                        assert response.status == 200 and response.getheader("X-Package-Source") == "JCDS"
                        assert response.read() == GOOD
                    assert counts["/good"] == 2
                    with request(port, "GET", "/packages/Test.pkg", {**headers, "Range": "bytes=5-9"}, **tls_options) as response:
                        assert response.status == 206 and response.read() == GOOD[5:10]
                    with request(port, "HEAD", "/Packages/Test.pkg", headers, **tls_options) as response:
                        assert response.status == 200 and not response.read()
                    with request(port, "GET", "/Packages/Test.pkg", **tls_options) as response:
                        assert response.status == 401, "Warm cache bypassed authentication."
                    proof = "Vollständiger Paketabruf mit den neuen Download-Zugangsdaten bestätigt"
                    gateway_log = root / (gateway.name + ".log")
                    assert proof not in gateway_log.read_text(), "Old credentials, HEAD or partial content verified the new pair."
                    with request(port, "GET", "/Packages/Test.pkg", headers, **tls_options) as response:
                        assert response.status == 200 and response.read() == GOOD
                    deadline = time.monotonic() + 2
                    while proof not in gateway_log.read_text() and time.monotonic() < deadline:
                        time.sleep(0.02)
                    assert gateway_log.read_text().count(proof) == 1
                    assert counts["/good"] == 2
                block["tls"] = {**tls, "requiredDNSNames": ["different.example.invalid"]}
                manifest.write_text(json.dumps(block))
                missing_san = subprocess.run([gateway, "--fixture-tls-cache", manifest, keychain],
                                             timeout=TIMEOUT, capture_output=True, text=True)
                assert missing_san.returncode != 0 and "lacks a required DNS" in missing_san.stderr
                block["tls"] = {"certificateSHA256": "0" * 64}
                manifest.write_text(json.dumps(block))
                wrong = subprocess.run([gateway, "--fixture-tls-cache", manifest, keychain],
                                       timeout=TIMEOUT, capture_output=True, text=True)
                assert wrong.returncode != 0 and "private key were not found" in wrong.stderr
        finally:
            subprocess.run([security, "delete-keychain", keychain], check=True, capture_output=True)
            assert subprocess.check_output(lists) == original
    print("HTTPS cold and local cache hits, HEAD and Range verified with a Keychain identity and intermediate chain.")
    print("Untrusted CA, wrong hostname, missing identity and plaintext were rejected.")
    print("HTTPS download authentication and verified credential rotation tested with a disposable Keychain.")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--tls":
        exercise_tls(Path(sys.argv[2]))
        raise SystemExit(0)
    if len(sys.argv) == 6 and sys.argv[1] == "--live":
        exercise_live_jamf(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4], int(sys.argv[5]))
        raise SystemExit(0)
    if len(sys.argv) == 8 and sys.argv[1] == "--https-client":
        _, _, base_url, ca_file, filename, length, sha3, source = sys.argv
        try:
            exercise_https_client(base_url, ca_file, filename, int(length), sha3, source)
        except (OSError, ValueError, IncompleteRead) as error:
            raise SystemExit(f"HTTPS client check failed: {error}") from error
        raise SystemExit(0)
    if len(sys.argv) != 2:
        raise SystemExit(
            f"Usage: {sys.argv[0]} [--tls] <Swift debug binary directory>\n"
            f"       {sys.argv[0]} --live <Swift debug binary directory> <private env> <filename> <bytes>\n"
            f"       {sys.argv[0]} --https-client <HTTPS origin> <root CA PEM> <filename> <bytes> <SHA3-512> <JCDS|LOCAL>"
        )
    binaries = Path(sys.argv[1])
    exercise_streaming(binaries)
    exercise_jamf(binaries)
    exercise_operations(binaries)
