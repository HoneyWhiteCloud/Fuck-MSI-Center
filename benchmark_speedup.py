"""Benchmark cold one-shot PowerShell vs. warm persistent worker latency.

Usage on Windows (elevated PowerShell / Command Prompt):
    python benchmark_speedup.py --command FanStatus --iterations 10

Usage on any OS (transport benchmark using a lightweight Python worker):
    python benchmark_speedup.py --simulate --iterations 20
"""

from __future__ import annotations

import argparse
import os
import statistics
import subprocess
import sys
import time
from pathlib import Path

import fuck_msi_center as gui


def bench_windows(command: str, iterations: int) -> None:
    if os.name != "nt":
        raise SystemExit("Live Windows benchmark requires Windows; pass --simulate on Linux/macOS.")

    args = [
        str(gui.POWERSHELL),
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(gui.API_CLI),
        "-Command",
        command,
        "-Json",
    ]

    print(f"Benchmarking '{command}' ({iterations} iterations each)...")

    cold_ms: list[float] = []
    for _ in range(iterations):
        t0 = time.perf_counter()
        code, _ = gui.run_process_oneshot(args)
        elapsed = (time.perf_counter() - t0) * 1000.0
        cold_ms.append(elapsed)
        if code != 0:
            print(f"  [warn] cold call returned exit code {code}")

    worker = gui.PersistentBackendWorker()
    try:
        t_warm0 = time.perf_counter()
        worker.execute("Invoke-FuckMsiCenter.ps1", ["-Command", command, "-Json"], is_write=False)
        first_warm_ms = (time.perf_counter() - t_warm0) * 1000.0

        warm_ms: list[float] = []
        for _ in range(iterations):
            t0 = time.perf_counter()
            code, _ = worker.execute(
                "Invoke-FuckMsiCenter.ps1", ["-Command", command, "-Json"], is_write=False
            )
            elapsed = (time.perf_counter() - t0) * 1000.0
            warm_ms.append(elapsed)
            if code != 0:
                print(f"  [warn] warm call returned exit code {code}")
    finally:
        worker.shutdown()

    cold_med = statistics.median(cold_ms)
    warm_med = statistics.median(warm_ms)
    speedup = cold_med / warm_med if warm_med > 0 else float("inf")
    print(f"Cold one-shot median : {cold_med:8.2f} ms (min={min(cold_ms):.2f} ms, max={max(cold_ms):.2f} ms)")
    print(f"Warm first call      : {first_warm_ms:8.2f} ms (includes 1-time worker startup + module load)")
    print(f"Warm steady median   : {warm_med:8.2f} ms (min={min(warm_ms):.2f} ms, max={max(warm_ms):.2f} ms)")
    print(f"Steady-state speedup : {speedup:8.1f}x faster")


def bench_simulated(iterations: int) -> None:
    """Measure process-spawn overhead vs. persistent NDJSON worker transport."""
    worker_code = (
        "import json, sys\n"
        "sys.stdout.write(json.dumps({'ready': True}) + '\\n')\n"
        "sys.stdout.flush()\n"
        "for line in sys.stdin:\n"
        "    req = json.loads(line)\n"
        "    if req.get('shutdown'):\n"
        "        sys.stdout.write(json.dumps({'id': req['id'], 'exitCode': 0, 'output': 'bye'}) + '\\n')\n"
        "        sys.stdout.flush()\n"
        "        break\n"
        "    sys.stdout.write(json.dumps({'id': req['id'], 'exitCode': 0, 'output': '{\"Success\":true}'}) + '\\n')\n"
        "    sys.stdout.flush()\n"
    )
    oneshot_code = "import json; print(json.dumps({'Success': True}))"

    cold_ms: list[float] = []
    for _ in range(iterations):
        t0 = time.perf_counter()
        subprocess.run([sys.executable, "-c", oneshot_code], stdout=subprocess.PIPE, check=True)
        cold_ms.append((time.perf_counter() - t0) * 1000.0)

    worker = gui.PersistentBackendWorker(command_builder=lambda: [sys.executable, "-u", "-c", worker_code])
    try:
        worker.prewarm()
        warm_ms: list[float] = []
        for _ in range(iterations):
            t0 = time.perf_counter()
            code, out = worker.execute("Invoke-FuckMsiCenter.ps1", ["-Command", "FanStatus", "-Json"], is_write=False)
            assert code == 0 and '"Success":true' in out
            warm_ms.append((time.perf_counter() - t0) * 1000.0)
    finally:
        worker.shutdown()

    cold_med = statistics.median(cold_ms)
    warm_med = statistics.median(warm_ms)
    speedup = cold_med / warm_med if warm_med > 0 else float("inf")
    print(f"Simulated cold spawn median : {cold_med:8.3f} ms")
    print(f"Simulated warm NDJSON median: {warm_med:8.3f} ms")
    print(f"Transport speedup           : {speedup:8.1f}x faster")


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark Fuck-MSI-Center cold vs. warm backend latency.")
    parser.add_argument("--command", default="FanStatus", help="Read-only backend command to benchmark on Windows.")
    parser.add_argument("--iterations", type=int, default=10, help="Number of timed iterations.")
    parser.add_argument("--simulate", action="store_true", help="Run cross-platform transport benchmark.")
    args = parser.parse_args()
    if args.simulate:
        bench_simulated(args.iterations)
    else:
        bench_windows(args.command, args.iterations)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
