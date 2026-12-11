#!/usr/bin/env python3
"""Measure HTTPS delivery of cached packages from a pilot cache."""

from __future__ import annotations

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from http.client import HTTPException, HTTPSConnection
from ipaddress import ip_address
from itertools import cycle, islice
import json
from math import ceil, isfinite
from pathlib import Path
import re
import socket
import ssl
import sys
from threading import Event, Lock
from time import monotonic, sleep
from urllib.parse import quote, unquote, urlsplit
from zlib import crc32


MIB = 1024 * 1024
CLOCK_TOLERANCE = 2
REQUEST_ERRORS = (OSError, HTTPException, ValueError)


class ColdPackage(ValueError):
    pass


@dataclass(frozen=True)
class Target:
    name: str
    host: str
    port: int
    path: str
    address: str | None


class GatewayConnection(HTTPSConnection):
    def __init__(self, target, context, timeout):
        super().__init__(target.host, target.port, context=context, timeout=timeout)
        self.address = target.address
        self.tls_context = context

    def connect(self):
        if self.address is None:
            super().connect()
        else:
            with socket.create_connection((self.address, self.port), self.timeout) as connection:
                self.sock = self.tls_context.wrap_socket(connection, server_hostname=self.host)


@dataclass(frozen=True)
class CachedPackage:
    target: Target
    length: int
    etag: str | None


@dataclass(frozen=True)
class Sample:
    package: CachedPackage
    headers_seconds: float
    download_seconds: float


@dataclass
class WorkerResult:
    samples: list[Sample] = field(default_factory=list)
    error: str | None = None


def positive(value):
    number = int(value)
    if number <= 0:
        raise argparse.ArgumentTypeError("must be a positive integer")
    return number


def positive_seconds(value):
    number = float(value)
    if not isfinite(number) or number <= 0:
        raise argparse.ArgumentTypeError("must be a positive duration in seconds")
    return number


def stage_spec(value):
    workers, separator, seconds = value.partition(":")
    if not separator:
        raise argparse.ArgumentTypeError("use PARALLEL:SECONDS")
    return positive(workers), positive_seconds(seconds)


def start_time(value):
    try:
        date = datetime.fromisoformat(value[:-1] + "+00:00" if value.endswith("Z") else value)
        if date.utcoffset() is not None:
            return date.astimezone(timezone.utc)
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("use an ISO 8601 timestamp with a timezone, for example 2026-12-09T12:00:00Z")


def utc_now():
    return datetime.now(timezone.utc)


def parse_targets(url, address, packages_file):
    parsed = urlsplit(url)
    if (parsed.scheme != "https" or not parsed.hostname or parsed.username is not None
            or parsed.query or parsed.fragment):
        raise ValueError("Provide an HTTPS gateway or package URL.")
    port = parsed.port if parsed.port is not None else 443
    if port == 0:
        raise ValueError("HTTPS port must be positive.")

    if packages_file is None:
        path = unquote(parsed.path)
        prefix, _, name = path.rpartition("/")
        if prefix not in ("/packages", "/Packages") or not name.endswith(".pkg"):
            raise ValueError("Provide an HTTPS package URL ending in .pkg or use --packages-file.")
        return [Target(name, parsed.hostname, port, quote(path, safe="/"), address)]

    if parsed.path not in ("", "/"):
        raise ValueError("Use the gateway origin without a path when supplying --packages-file.")
    names = {}
    for number, line in enumerate(packages_file.read_text(encoding="utf-8-sig").splitlines(), start=1):
        name = line.strip()
        if not name or name.startswith("#"):
            continue
        if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+() -]{0,250}\.pkg", name) is None:
            raise ValueError(f"Invalid package filename in {packages_file.name}, line {number}.")
        names[name] = None
    if not names:
        raise ValueError("The package list is empty.")
    return [Target(name, parsed.hostname, port, "/packages/" + quote(name, safe=""), address) for name in names]


def client_context(ca_file, insecure):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    if insecure:
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
    elif ca_file is None:
        context.load_default_certs()
    else:
        data = ca_file.read_bytes()
        if b"-----BEGIN CERTIFICATE-----" in data:
            context.load_verify_locations(cadata=data.decode("ascii"))
        else:
            context.load_verify_locations(cadata=data)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.set_alpn_protocols(["http/1.1"])
    return context


def read_metadata(response, target, accepted_sources):
    if response.status != 200:
        raise ValueError(f"HTTP {response.status} {response.reason}")
    source = response.getheader("X-Package-Source")
    if source not in accepted_sources:
        expected = ", ".join(accepted_sources)
        raise ValueError(f"Expected {expected}; got {source or 'no source header'}.")
    length = int(response.getheader("Content-Length", "0"))
    if length <= 0:
        raise ValueError("Missing or invalid package length.")
    return CachedPackage(target, length, response.getheader("ETag"))


def preflight(target, context, timeout):
    with closing(GatewayConnection(target, context, timeout)) as connection:
        connection.request("HEAD", target.path)
        with connection.getresponse() as response:
            if response.status == 503 and response.getheader("Retry-After") == "1":
                raise ColdPackage("Package is not in the cache. Run --prepare-only first.")
            return read_metadata(response, target, ("LOCAL",))


def download(target, expected, context, timeout, stop):
    started = monotonic()
    accepted_sources = ("JCDS", "INFLIGHT", "LOCAL") if expected is None else ("LOCAL",)
    with closing(GatewayConnection(target, context, timeout)) as connection:
        connection.request("GET", target.path)
        with connection.getresponse() as response:
            headers_at = monotonic()
            package = read_metadata(response, target, accepted_sources)
            if expected is not None and package != expected:
                raise ValueError("Package length or ETag changed during the test.")
            received = 0
            while received < package.length:
                if stop.is_set():
                    return None
                if monotonic() - started >= timeout:
                    raise TimeoutError("Package download reached the request time limit.")
                chunk = response.read1(min(MIB, package.length - received))
                if not chunk:
                    raise ValueError(f"Incomplete download ({received}/{package.length} bytes).")
                received += len(chunk)
            finished = monotonic()
            if finished - started >= timeout:
                raise TimeoutError("Package download reached the request time limit.")
    return Sample(package, headers_at - started, finished - started)


def prepare_packages(targets, context, timeout, prime, show=True):
    packages = []
    filled = False
    for target in targets:
        try:
            try:
                package = preflight(target, context, timeout)
            except ColdPackage:
                if not prime:
                    raise
                print(f"Filling cache · {target.name}", flush=True)
                downloaded = download(target, None, context, timeout, Event())
                filled = True
                package = preflight(target, context, timeout)
                if downloaded is None or downloaded.package != package:
                    raise ValueError("Downloaded package differs from the published cache entry.")
        except REQUEST_ERRORS as error:
            raise ValueError(f"{target.name}: {error}") from error
        packages.append(package)
        if show:
            print(f"LOCAL · {target.name} · {package.length / MIB:.2f} MiB", flush=True)
    if filled and prepare_packages(targets, context, timeout, prime=False, show=False) != packages:
        raise ValueError("Package metadata changed while filling the cache.")
    return packages


def worker(rotation, rotation_lock, context, timeout, end, stop):
    result = WorkerResult()
    while monotonic() < end and not stop.is_set():
        with rotation_lock:
            package = next(rotation)
        try:
            sample = download(package.target, package, context, timeout, stop)
            if sample is not None:
                result.samples.append(sample)
        except REQUEST_ERRORS as error:
            result.error = f"{package.target.name}: {error}"
            stop.set()
            break
    return result


def percentile95(values):
    values = sorted(values)
    return round(values[ceil(len(values) * 0.95) - 1] * 1000, 2) if values else None


def latency_text(value):
    return f"{value:.0f} ms" if value is not None else "—"


def stage(packages, context, timeout, workers, seconds, rotation_offset):
    stop = Event()
    rotation = islice(cycle(packages), rotation_offset, None)
    rotation_lock = Lock()
    started_at = utc_now()
    print(f"\n{workers} parallel · {seconds:g} s · {started_at.isoformat()}", flush=True)
    started = monotonic()
    with ThreadPoolExecutor(max_workers=workers) as executor:
        end = started + seconds
        futures = [executor.submit(worker, rotation, rotation_lock, context, timeout, end, stop)
                   for _ in range(workers)]
        try:
            results = [future.result() for future in futures]
        except KeyboardInterrupt:
            stop.set()
            raise
    elapsed = monotonic() - started
    samples = [sample for result in results for sample in result.samples]
    errors = [result.error for result in results if result.error is not None]
    if not samples and not errors:
        errors.append("No downloads completed during this stage.")
    completed = len(samples)
    payload = sum(sample.package.length for sample in samples)
    counts = Counter(sample.package.target.name for sample in samples)
    header_p95 = percentile95(sample.headers_seconds for sample in samples)
    download_p95 = percentile95(sample.download_seconds for sample in samples)
    print(f"  {completed} completed · {len(errors)} errors · {elapsed:.1f} s elapsed")
    print(f"  {completed / elapsed:.2f} requests/s · {payload / elapsed / MIB:.1f} MiB/s"
          f" · {payload * 8 / elapsed / 1_000_000:.0f} Mbit/s")
    print(f"  p95 response headers {latency_text(header_p95)} · p95 full download {latency_text(download_p95)}")
    if len(packages) > 1:
        for package in packages:
            name = package.target.name
            print(f"  {name}: {counts[name]} completed")
    for error in dict.fromkeys(errors):
        print(f"  Stopped: {error}")
    return {
        "started_at": started_at.isoformat(),
        "elapsed_seconds": elapsed,
        "completed": completed,
        "bytes": payload,
        "headers_p95_ms": header_p95,
        "download_p95_ms": download_p95,
        "completed_by_package": dict(counts),
        "errors": errors,
    }


def wait_for_stage(anchor, target_time):
    remaining = anchor - monotonic()
    if remaining > 0:
        print(f"Waiting for the stage at {target_time.isoformat()}", flush=True)
        sleep(remaining)
    if monotonic() - anchor > CLOCK_TOLERANCE:
        raise ValueError(f"Missed scheduled stage at {target_time.isoformat()}. Increase --stage-gap if a previous stage drained late.")


def run_test(args, targets, context):
    packages = prepare_packages(targets, context, args.timeout, args.prepare_only)
    if args.check_only or args.prepare_only:
        print(f"Cache checks passed for {len(packages)} packages.")
        return 0
    plan = args.stages or [(level, args.seconds) for level in args.levels or (1, 4, 8, 16)]
    report_dir = args.report_dir
    client_id = args.client_id
    run_at = utc_now()
    run_anchor = monotonic()
    if args.start_at is not None and (args.start_at - run_at).total_seconds() <= 0:
        raise ValueError("The common start time must be in the future when preflight finishes.")
    report_path = None
    if report_dir is not None:
        report_dir.mkdir(parents=True, exist_ok=True)
        slug = re.sub(r"[^A-Za-z0-9_.-]", "_", client_id)[:100] or "client"
        report_path = report_dir / f"{slug}-{run_at.strftime('%Y%m%dT%H%M%S.%fZ')}.json"
    report = {
        "schema_version": 1,
        "client_id": client_id,
        "target": args.url,
        "plan": plan,
        "scheduled_start": args.start_at.isoformat() if args.start_at else None,
        "stage_gap_seconds": args.stage_gap,
        "package_names": [package.target.name for package in packages],
        "stages": [],
        "status": "failed",
    }
    offset = crc32(client_id.encode()) % len(packages)
    elapsed_plan = 0.0
    print(f"Client · {client_id} · {len(packages)} packages", flush=True)
    try:
        for index, (workers, seconds) in enumerate(plan):
            if args.start_at is not None:
                target_time = args.start_at + timedelta(seconds=elapsed_plan)
                anchor = run_anchor + (target_time - run_at).total_seconds()
                wait_for_stage(anchor, target_time)
            elif index and args.stage_gap:
                sleep(args.stage_gap)
            result = stage(packages, context, args.timeout, workers, seconds, offset)
            report["stages"].append(result)
            if result["errors"]:
                return 1
            elapsed_plan += seconds + args.stage_gap
        report["status"] = "completed"
        return 0
    except (KeyboardInterrupt, ValueError) as error:
        report["status"] = "interrupted" if isinstance(error, KeyboardInterrupt) else "failed"
        report["failure"] = str(error) or "Test interrupted."
        raise
    finally:
        if report_path is not None:
            with report_path.open("x", encoding="utf-8") as output:
                json.dump(report, output, indent=2)
                output.write("\n")
            print(f"Report: {report_path}", flush=True)


def summarize(paths):
    reports = [json.loads(path.read_text()) for path in paths]
    first = reports[0]
    fields = ("schema_version", "target", "plan", "scheduled_start", "stage_gap_seconds", "package_names")
    if first["schema_version"] != 1 or any(any(report[field] != first[field] for field in fields) for report in reports):
        raise ValueError("Use reports from the same target, package list, plan and start time.")
    if len(reports) > 1 and not first["scheduled_start"]:
        raise ValueError("Use --start-at on all clients for an aggregate throughput result.")
    if len({report["client_id"] for report in reports}) != len(reports):
        raise ValueError("Use one report per client ID.")
    for index, (workers, _) in enumerate(first["plan"]):
        results = [report["stages"][index] for report in reports if index < len(report["stages"])]
        if not results:
            continue
        starts = [datetime.fromisoformat(item["started_at"]) for item in results]
        ends = [start + timedelta(seconds=item["elapsed_seconds"]) for start, item in zip(starts, results)]
        elapsed = (max(ends) - min(starts)).total_seconds()
        if elapsed <= 0:
            raise ValueError("Invalid measurement interval in report.")
        payload = sum(item["bytes"] for item in results)
        completed = sum(item["completed"] for item in results)
        failures = sum(len(item["errors"]) for item in results)
        print(f"{workers} per client · {len(results)}/{len(reports)} clients reported"
              f" · {completed} completed · {failures} errors")
        print(f"  {payload * 8 / elapsed / 1_000_000:.0f} Mbit/s aggregate"
              f" · {completed / elapsed:.2f} requests/s · {elapsed:.1f} s")
    for report in reports:
        if report["status"] != "completed":
            print(f"{report['client_id']}: {report['status']} {report.get('failure', '')}".rstrip())
    return 0 if all(report["status"] == "completed" for report in reports) else 1


def main(argv=None):
    arguments = sys.argv[1:] if argv is None else argv
    if arguments and arguments[0] == "summarize":
        parser = argparse.ArgumentParser(prog="cache-stress.py summarize", description="Combine synchronized client reports")
        parser.add_argument("reports", type=Path, nargs="+")
        try:
            return summarize(parser.parse_args(arguments[1:]).reports)
        except (OSError, KeyError, TypeError, ValueError) as error:
            parser.exit(1, f"Cannot summarize reports: {error}\n")

    parser = argparse.ArgumentParser(description=__doc__, epilog="Combine results with cache-stress.py summarize REPORT ...")
    parser.add_argument("url", help="HTTPS URL of a cached .pkg, or gateway origin with --packages-file")
    parser.add_argument("--packages-file", type=Path, help="Text file with one .pkg filename per line")
    trust = parser.add_mutually_exclusive_group()
    trust.add_argument("--ca-file", type=Path, help="Trusted root CA in PEM or DER format")
    trust.add_argument("--insecure", action="store_true", help="Skip TLS certificate and hostname verification")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check-only", action="store_true", help="Check that all listed packages are cached")
    mode.add_argument("--prepare-only", action="store_true", help="Fetch each cold package once, then exit without load testing")
    parser.add_argument("--connect-ip", type=ip_address, help="Gateway IP to use instead of DNS")
    stages = parser.add_mutually_exclusive_group()
    stages.add_argument("--levels", type=positive, nargs="+",
                        help="Parallel downloads at each stage (default: 1 4 8 16)")
    stages.add_argument("--stages", type=stage_spec, nargs="+", metavar="PARALLEL:SECONDS",
                        help="Parallel downloads and duration for each stage")
    parser.add_argument("--seconds", type=positive_seconds, default=90,
                        help="Seconds to start requests per stage for --levels (default: 90)")
    parser.add_argument("--timeout", type=positive_seconds, default=120,
                        help="Network timeout and download time limit in seconds (default: 120)")
    parser.add_argument("--start-at", type=start_time, help="Common ISO 8601 start time with timezone")
    parser.add_argument("--stage-gap", type=positive_seconds,
                        help="Seconds between scheduled stages (default: 45 with --start-at, otherwise no wait)")
    parser.add_argument("--client-id", default=socket.gethostname(), help="Unique client name for this run")
    parser.add_argument("--report-dir", type=Path, help="Write a JSON report into this directory")
    args = parser.parse_args(arguments)
    if args.stage_gap is None:
        args.stage_gap = 45 if args.start_at is not None else 0
    try:
        targets = parse_targets(args.url, str(args.connect_ip) if args.connect_ip else None, args.packages_file)
        context = client_context(args.ca_file, args.insecure)
        if args.insecure:
            print("TLS certificate verification disabled for this run.", flush=True)
        return run_test(args, targets, context)
    except (OSError, HTTPException, ValueError) as error:
        parser.exit(1, f"Test stopped: {error}\n")
    except KeyboardInterrupt:
        parser.exit(130, "\nTest interrupted.\n")


if __name__ == "__main__":
    raise SystemExit(main())
