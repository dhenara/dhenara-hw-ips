# LPDDR5 controller regression

Run all commands from the hardware IP repository root. Record `git rev-parse HEAD` and `git status --short`. The native checkers read Git metadata. Set `OUT` to a fresh absolute directory in writable scratch storage outside the checkout. Keep each launch’s output and work separate.

## Discover checks

Make and Python suffice for the script-based inventory. Read `test_lists` for channel families, connected steps and their smoke subsets. Add `SUITE=channel` or `SUITE=connected` to `make list-checks` to restrict the inventory to the corresponding checker. Each connected `test_inputs` entry gives the outer command’s `timeout_seconds`, including 300 seconds beyond its native step deadline for initialization and final report writing.

```sh
mkdir -p "$OUT"
export DHENARA_AGENT_TOOL_STORAGE_ROOT="$OUT/tools" PYTHONDONTWRITEBYTECODE=1
export BUILD_NAME="lpddr5-$(python3 -c 'from uuid import uuid4; print(uuid4().hex)')"
make --no-print-directory list-checks INVENTORY="$OUT/checks.json"
cat "$OUT/checks.json"
python3 ips/lpddr5_mc/dv/channel/check.py --help
make regress SUITE=connected CHECK_ARGS=--dry-run ARTIFACT_DIR="$OUT/plan"
```

## Prepare tools

For the full suite use Linux amd64, Python 3.13.18, pip, dpkg-deb, GCC/G++ and GNU Make. Run `make prepare` with the tool storage variable set as above. It installs the pinned tools under that root. For the contract checks alone run `make -f ips/lpddr5_mc/Makefile check REPORT="$OUT/contracts.json"`. Run the full owning and connected suites together with `make regress ARTIFACT_DIR="$OUT/full" BUILD_SUBDIR="$BUILD_NAME"`. Set `SUITE=owning` to limit the selection or add `CHECK_ARGS=--require-clean` for clean-source reproduction.

For focused channel or connected checks on a Debian Linux amd64 or arm64 workstation with Verilator 5.006-3, Make, Python, GCC/G++, Perl and zlib development headers already installed, expose the installed compiler under the checker’s expected path. Use this setup in a fresh tool directory in place of downloading the amd64 package.

```sh
test "$(dpkg-query -W -f='${Version}' verilator)" = 5.006-3 &&
  mkdir -p "$OUT/tools/lpddr5-contracts/verilator-5.006-3" &&
  ln -s /usr "$OUT/tools/lpddr5-contracts/verilator-5.006-3/usr"
```

## Channel and connected tests

These checkers use deterministic vectors and have no seed option. Choose a channel `FAMILY` such as `ecc` for a single run. For a suite set `FAMILIES` to the space-separated members of the selected list in `checks.json`. The channel smoke selection is `ecc data wck config scheduler`. Use a separate case directory per family. The loop keeps running after a failed case and returns failure if any case fails.

```sh
(
  failed=0
  for family in ${FAMILIES:-"${FAMILY:?Set FAMILY or FAMILIES}"}; do
    mkdir -p "$OUT/$family" || exit 1
    python3 ips/lpddr5_mc/dv/channel/check.py --family "$family" --report "$OUT/$family/result.json" --build-name "$BUILD_NAME-$family" >"$OUT/$family/process.log" 2>&1 || failed=1
  done
  exit "$failed"
)
```

For connected checks, choose one command. The first runs the complete connected suite. For the second set `STEPS` to `controller datapath` for smoke or one exact step for a focused rerun. Both smoke steps have native deadlines of 1,800 seconds. Read the dry-run plan for the other native deadlines.

```sh
make regress SUITE=connected ARTIFACT_DIR="$OUT/connected" BUILD_SUBDIR="$BUILD_NAME"
make regress SUITE=connected STEPS="$STEPS" ARTIFACT_DIR="$OUT/connected" BUILD_SUBDIR="$BUILD_NAME"
```

## Optional manifest tests

Use a `hw-regress` executable supporting ordered RTL file lists on PATH or set `HW_REGRESS` to its absolute path. Override the simulator with `VERILATOR` if needed. The [manifest](tools/dhenara/hw-regress.yaml) owns targets, simulator timeouts, test lists and checker arguments. The `control-smoke` list exercises notification and coordinator. The `controller-acceptance` list adds the wrapper, bridge, ECC, maintenance and generated-register checks.

```sh
make list-tests INVENTORY="$OUT/inventory.json"
cat "$OUT/inventory.json"
```

Set `LIST` to the requested inventory list or `TEST` to one exact test, for example `notification`. Set `SEED` to the recorded seed or the default `2095`. Choose one launch command. To precompile the notification target use `make compile TARGET=notification BUILD_DIR="$OUT/build"`. Supplying that absolute `BUILD_DIR` on subsequent launches reuses matching compile inputs.

```sh
make regress TEST_LIST="$LIST" SEED="$SEED" ARTIFACT_DIR="$OUT/run"
make regress TEST="$TEST" SEED="$SEED" ARTIFACT_DIR="$OUT/run"
```

## Verify and reproduce

For channel checks inspect `$OUT/<family>/result.json` and `result.log` for lint and simulation results. Check `process.log` for setup failures. For connected checks read `$OUT/connected/report.json`, each `<step>/step.json` and the adjacent reports and logs. A timeout may leave later steps unstarted. For a manifest run read `$OUT/run/summary.json`, `<test>/result.json` and the compile, result and checker logs. Verify the entire requested selection and record missing, skipped or failing checks.

Reproduce on the original checkout with the exact local changes, selected tests, simulator, deadlines, options and seed where supported. Repeat on the candidate with new output and a fresh build name. Check a passing control and the affected suite. Keep changed-input diagnostics separate. A component pass establishes only the checked component behavior.
