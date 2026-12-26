# LPDDR5 synthesis trials

[trial.py](trial.py) uses the ordered [controller file list](../rtl/files.f) and the Slang frontend in Pyosys. The default flow builds a flattened word-level netlist, collects memories and runs Yosys `check -assert`. It stops before fine synthesis and technology mapping. The optional `--elaborate-only` check stops after compiling the SystemVerilog hierarchy.

## Run

Use Linux x86-64 with Python 3.13.18 and a clean checkout of the hardware IP repository. From the repository root, set `OUT` to a fresh absolute path outside the checkout. The following commands install Pyosys in a separate environment and run the controller frontend and two small synthesis cases.

```sh
set -eu
: "${OUT:?Set OUT to a fresh absolute directory outside the checkout}"
python3 -m venv "$OUT/tools"
PY="$OUT/tools/bin/python"
"$PY" -m pip install --only-binary=:all: pyosys==0.72
TRIAL=ips/lpddr5_mc/syn/trial.py
"$PY" "$TRIAL" --case controller --elaborate-only --out "$OUT/controller-elaboration"
"$PY" "$TRIAL" --case fifo --out "$OUT/fifo"
"$PY" "$TRIAL" --case epochs --out "$OUT/epochs"
```

Run one larger target at a time. For example, this command sets a higher Slang loop expansion limit for the minimum host configuration.

```sh
"$PY" "$TRIAL" --case host-min --unroll-limit 100000 --out "$OUT/host-min"
```

| Case | Synthesis top and configuration |
| --- | --- |
| `fifo` | Asynchronous FIFO with 16 entries of 32 bits |
| `epochs` | Write-link ECC epoch owner with its normal rank and entry counts |
| `scheduler-min` | Channel scheduler with queue depth 16 |
| `host-min` | Host core with one port, one channel, one rank, AXI64, 4-bit IDs, 32-bit addresses and depth 16 |
| `host-default` | Host core with two ports, two channels, one rank, AXI128, 8-bit IDs, 40-bit addresses and depth 64 |
| `controller` | Complete wrapper and its default configuration |

Each call uses a fresh directory, one parsing thread, a 180-second wall deadline and a 3072 MiB limit on worker virtual address space. Adjust `--timeout` and `--memory-mib` for the available machine. An exhausted loop bound, timeout or allocation failure leaves the netlist unqualified. Inspect the first diagnostic in `yosys.log` and record a new output directory for a changed experiment.

## Read the evidence

`report.json` records the Git revision, dirty status, RTL hashes, tool version, commands, limits, elapsed time and outcome. A worker failure, timeout or changed input returns a nonzero process status. Accept results only for the matching source and requested scope. The controller frontend can pass while a later synthesis pass fails.

Successful coarse synthesis also produces `netlist-stats.json`. Inspect the cell histogram and each collected memory's width, depth and read/write port counts. The counts describe word-level logic. A 16-word FIFO should retain a 32-bit memory with one write port and one read port. A missing inferred array warrants review of register expansion, constant propagation and the target memory library.

At the [default host parameters](../rtl/host/lpddr5_mc_host_core.sv#L4), the payload and strobe declarations contain 256 slots × 256 beats × 288 bits, or 2.25 MiB before optimization. The two AXI write processes and sixteen completion write processes can target this storage through dynamic indices. Inspect port sharing and address banking before choosing SRAM macros. Compare the queue selection paths at minimum and default depth with target timing constraints. A successful coarse run alone cannot establish RAM mapping, physical area, CDC safety or the 800 MHz clock target. Carry the [host](../constraints/host/README.md) and [channel](../constraints/channel/README.md) clock and crossing requirements into the target implementation flow.
