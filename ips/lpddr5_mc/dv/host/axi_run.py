"""Actual RTL asynchronous AXI admission, reset settlement and transport measurement."""

import argparse
import hashlib
import json
import os
import re
import subprocess
import time
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--build-subdir", default="host-axi")
    parser.add_argument("--default-only", action="store_true")
    parser.add_argument(
        "--epoch-stress", action="store_true", help="Exercise two full generation rollovers on the default variant"
    )
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9_-]+", args.build_subdir):
        parser.error("build subdirectory must be a simple name")
    if args.report.exists():
        parser.error("report exists; choose a new path")
    repo = Path(__file__).resolve().parents[4]
    storage = Path(os.environ["DHENARA_AGENT_TOOL_STORAGE_ROOT"])
    tool = storage / "lpddr5-contracts/verilator-5.006-3"
    verilator = str(tool / "usr/bin/verilator")
    env = dict(os.environ, VERILATOR_ROOT=str(tool / "usr/share/verilator"), VERILATOR_BIN="../../bin/verilator_bin")
    out = storage / args.build_subdir
    out.mkdir(parents=True, exist_ok=True)
    args.report.parent.mkdir(parents=True, exist_ok=True)
    records = []
    paths: set[Path] = {Path(__file__).resolve(), repo / "ips/lpddr5_mc/dv/host/axi/lpddr5_mc_axi_bridge_tb.sv"}

    def include_list(relative: str) -> None:
        path = repo / relative
        if path in paths:
            return
        paths.add(path)
        for raw in path.read_text().splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("-f "):
                include_list(line[3:].strip())
            elif line.endswith(".sv"):
                paths.add(repo / line)
            else:
                raise ValueError(f"Unsupported source-list entry: {relative}: {line}")

    include_list("ips/lpddr5_mc/rtl/host/axi-files.f")
    manifest = {str(p.relative_to(repo)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(paths)}
    source_commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
    source_dirty = bool(subprocess.check_output(["git", "status", "--porcelain"], cwd=repo, text=True))

    def run(argv: list[str], label: str) -> str:
        start = time.monotonic()
        result = subprocess.run(argv, cwd=repo, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        log = args.report.parent / (args.report.stem + "-" + label + ".log")
        log.write_text(result.stdout)
        records.append(
            {"argv": argv, "seconds": time.monotonic() - start, "exit_code": result.returncode, "log": str(log)}
        )
        print(label, result.returncode, flush=True)
        if result.returncode or label.startswith("run"):
            print(result.stdout, end="", flush=True)
        result.check_returncode()
        return result.stdout

    version = run([verilator, "--version"], "version").strip()
    if not version.startswith("Verilator 5.006 "):
        raise SystemExit("Unqualified simulator version")
    common = [
        verilator,
        "--assert",
        "-Wall",
        "--public-flat-rw",
        "--timescale",
        "1ns/1ps",
        "-f",
        "ips/lpddr5_mc/rtl/host/axi-files.f",
    ]
    default_variant = (128, 16, 8, 40)
    variants = [default_variant]
    if not args.default_only:
        variants.extend([(64, 16, 4, 32), (128, 32, 8, 36), (256, 64, 16, 40)])
    observed = []
    for bits, depth, ids, addresses in variants:
        name = f"b{bits}-d{depth}-i{ids}-a{addresses}"
        build = out / name
        run(
            [
                *common,
                "--binary",
                "--timing",
                "--top-module",
                "lpddr5_mc_axi_bridge_tb",
                "-j",
                "2",
                "--Mdir",
                str(build),
                f"-GDATA_BITS={bits}",
                f"-GDEPTH={depth}",
                f"-GID_BITS={ids}",
                f"-GADDRESS_BITS={addresses}",
                "ips/lpddr5_mc/dv/host/axi/lpddr5_mc_axi_bridge_tb.sv",
            ],
            "compile-" + name,
        )
        stress = args.epoch_stress and (bits, depth, ids, addresses) == default_variant
        simulation = [str(build / "Vlpddr5_mc_axi_bridge_tb")]
        if stress:
            simulation.append("+epoch_stress")
        output = run(simulation, "run-" + name)
        lines = output.splitlines()
        if not any(line.startswith("AXI_BRIDGE_PASS ") for line in lines):
            raise SystemExit(f"{name}: missing actual RTL completion witness")
        if lines.count("AXI_POSTED_RETIREMENT_ABORT_PASS") != 1:
            raise SystemExit(f"{name}: expected exactly one posted retirement abort witness")
        epochs = [line for line in lines if "AXI_GENERATION_EPOCH_PASS" in line or "AXI_EPOCH_MULTISLOT_PASS" in line]
        expected = (
            [
                "AXI_EPOCH_MULTISLOT_PASS outstanding=2 remaining_slot=1 generation=ffff",
                "AXI_GENERATION_EPOCH_PASS slots=2 read=65537 write=65536 imports=131073",
            ]
            if stress
            else []
        )
        if epochs != expected:
            raise SystemExit(f"{name}: expected rollover witnesses {expected!r}, got {epochs!r}")
        observed.append(output)
    source_changed = any(
        hashlib.sha256((repo / path).read_bytes()).hexdigest() != digest for path, digest in manifest.items()
    )
    report = {
        "source_commit": source_commit,
        "source_dirty": source_dirty,
        "source_sha256": manifest,
        "source_changed_during_run": source_changed,
        "result": "failed" if source_changed else "passed",
        "simulator": version,
        "epoch_stress": args.epoch_stress,
        "commands": records,
        "observed": observed,
        "limitations": [
            "The memory-facing fixture is an independent transport consumer, not controller throughput.",
            "Lease admission is measured at AXI400/core800 with separate steady and startup/drain windows; "
            "the final memory benchmark remains pending.",
            "Digital simulation does not establish physical CDC/metastability qualification.",
        ],
    }
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    if source_changed:
        raise SystemExit("Source changed during AXI regression")


if __name__ == "__main__":
    main()
