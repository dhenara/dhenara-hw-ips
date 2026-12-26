"""Bounded, technology-independent synthesis using the controller RTL file list."""

import argparse
import hashlib
import json
import multiprocessing
import os
import resource
import subprocess
import sys
import time
from collections import Counter
from importlib import import_module
from importlib.metadata import version
from pathlib import Path

RTL = Path("ips/lpddr5_mc/rtl")
CASES = {
    "fifo": ("lpddr5_mc_async_fifo", {}),
    "epochs": ("lpddr5_mc_write_epochs", {}),
    "scheduler-min": ("lpddr5_mc_scheduler", {"QUEUE_DEPTH": 16}),
    "host-min": (
        "lpddr5_mc_host_core",
        {"PORTS": 1, "CHANNELS": 1, "RANKS": 1, "DATA_BITS": 64, "ID_BITS": 4, "ADDRESS_BITS": 32, "DEPTH": 16},
    ),
    "host-default": ("lpddr5_mc_host_core", {}),
    "controller": ("lpddr5_mc", {}),
}


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source_manifest() -> dict[str, str]:
    paths = [RTL / "files.f"]
    paths.extend(RTL / name for name in paths[0].read_text().splitlines() if name)
    return {str(p): digest(p) for p in paths}


def synthesize(out: Path, commands: list[str], memory_mib: int, elaborate_only: bool) -> None:
    # Keep a frontend failure or memory cap from taking the report writer down.
    with (out / "yosys.log").open("wb") as log:
        os.dup2(log.fileno(), 1)
        os.dup2(log.fileno(), 2)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    limit = memory_mib * 1024 * 1024
    resource.setrlimit(resource.RLIMIT_AS, (limit, limit))
    os.chdir(RTL)
    ys = import_module("pyosys.libyosys")

    design = ys.Design()
    for command in commands:
        ys.run_pass(command, design)
    if elaborate_only:
        return
    cells = Counter()
    memories = {}
    for cell in design.top_module().selected_cells():
        kind = cell.type.str()
        cells[kind] += 1
        if kind == "$mem_v2":
            memories[cell.name.str()] = {
                key.str().lstrip("\\"): value.as_int()
                for key, value in cell.parameters.items()
                if key.str().lstrip("\\") in {"WIDTH", "SIZE", "RD_PORTS", "WR_PORTS"}
            }
    result = {"cells": cells, "memories": memories}
    (out / "netlist-stats.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", required=True, choices=CASES)
    parser.add_argument("--out", required=True, type=Path, help="fresh directory outside the source tree")
    parser.add_argument("--elaborate-only", action="store_true", help="stop at the compiled SystemVerilog hierarchy")
    parser.add_argument("--unroll-limit", type=int, help="override the Slang lowering bound for each process")
    parser.add_argument("--memory-mib", type=int, default=3072)
    parser.add_argument("--timeout", type=int, default=180, help="wall time in seconds")
    args = parser.parse_args()
    if args.unroll_limit is not None and args.unroll_limit <= 0:
        parser.error("unroll limit must be positive")
    if args.memory_mib <= 0 or args.timeout <= 0:
        parser.error("both resource limits must be positive")
    if not (RTL / "files.f").is_file():
        parser.error("run this command from the hardware IP repository root")
    out = args.out.resolve()
    if out.is_relative_to(Path.cwd()) or out.exists():
        parser.error("choose a fresh output directory outside the repository")
    top, params = CASES[args.case]
    options = [f"-G {key}={value}" for key, value in params.items()]
    if args.elaborate_only:
        options.append("--ast-compilation-only")
    if args.unroll_limit is not None:
        options.append(f"--unroll-limit={args.unroll_limit}")
    commands = [" ".join([f"read_slang -j 1 --timescale 1ns/1ps --top {top}", *options, "-F files.f"])]
    if not args.elaborate_only:
        commands.extend([f"synth -top {top} -flatten -run begin:fine", "check -assert", "stat"])
    source = source_manifest()
    report = {
        "source_commit": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
        "source_dirty": bool(subprocess.check_output(["git", "status", "--porcelain"])),
        "source_sha256": source,
        "script_sha256": digest(Path(__file__)),
        "python": sys.version,
        "pyosys": version("pyosys"),
        "case": args.case,
        "commands": commands,
        "memory_limit_mib": args.memory_mib,
        "timeout_seconds": args.timeout,
        "scope": "SystemVerilog elaboration only"
        if args.elaborate_only
        else "Coarse synthesis through memory collection, before technology mapping and timing analysis",
    }
    out.mkdir(parents=True)
    start = time.monotonic()
    run = multiprocessing.get_context("spawn").Process(
        target=synthesize, args=(out, commands, args.memory_mib, args.elaborate_only)
    )
    run.start()
    run.join(args.timeout)
    timed_out = run.is_alive()
    if timed_out:
        run.kill()
        run.join()
    changed = source_manifest() != source
    complete = args.elaborate_only or (out / "netlist-stats.json").is_file()
    passed = run.exitcode == 0 and not timed_out and not changed and complete
    report.update(
        status="passed" if passed else "failed",
        exit_code=run.exitcode,
        timed_out=timed_out,
        elapsed_seconds=round(time.monotonic() - start, 3),
        source_changed=changed,
        peak_child_rss_kib=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
    )
    (out / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(args.case, report["status"], out / "report.json")
    if not passed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
