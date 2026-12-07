"""List native LPDDR5 channel and connected checks without launching a simulator."""

import argparse
import json
import sys
from pathlib import Path

from check_controller import IP, plan

sys.path.insert(0, str(IP.parents[1]))
from ips.lpddr5_mc.dv.channel.families import FAMILIES  # noqa: E402


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", choices=("all", "channel", "connected"), default="all")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.output and not args.output.is_absolute():
        parser.error("pass an absolute inventory path")

    steps = plan(IP, "inventory", "connected")
    lists = {
        "channel": list(FAMILIES),
        "connected": [step["name"] for step in steps],
        "channel-smoke": ["ecc", "data", "wck", "config", "scheduler"],
        "connected-smoke": ["controller", "datapath"],
    }
    for suite in ("channel", "connected"):
        missing = set(lists[f"{suite}-smoke"]) - set(lists[suite])
        if missing:
            parser.error(f"{suite} smoke checks unavailable: {sorted(missing)}")
    if args.suite != "all":
        lists = {name: lists[name] for name in (args.suite, f"{args.suite}-smoke")}
    # Leave time for the outer process to record the child's timeout and write its reports.
    inventory = {
        "test_lists": lists,
        "test_inputs": {
            step["name"]: {"timeout_seconds": step["timeout_seconds"] + 300} for step in steps if "connected" in lists
        },
    }
    report = json.dumps(inventory, indent=2) + "\n"
    if args.output:
        args.output.write_text(report, encoding="utf-8")
    else:
        sys.stdout.write(report)


if __name__ == "__main__":
    main()
