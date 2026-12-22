#!/usr/bin/env bash
# Run the Tiny Tapeout hardening flow (LibreLane 3.0.17 in Docker) on this
# machine, with the same commands and pinned tools as the CI "gds" job.
#
#   flow/harden.sh NAME                      # full run, exactly as CI
#   flow/harden.sh NAME --to OpenROAD.CTS    # stop after a step (LibreLane step id)
#   flow/harden.sh NAME --from OpenROAD.GlobalRouting   # resume runs/wokwi from a step
#   flow/harden.sh NAME -c RUN_POST_GRT_RESIZER_TIMING=1  # one-off config override
#
# LibreLane works in runs/wokwi (as in CI); afterwards it is copied to
# runs/NAME, flow/qor.py prints the per-step report against run 3, and
# flow/check.sh runs the precheck and gate-level test (NO_CHECKS=1 skips them).
# Step ids: python -m librelane --flow classic --help-steps, or the folder
# names in a run (13-openroad-floorplan is OpenROAD.Floorplan).
#
# Setup (once): .venv-harden with librelane==3.0.17 and tt/requirements.txt,
# tt/ = tt-support-tools at the commit pinned in .github/workflows/gds.yaml,
# Docker Desktop running, sky130A 8afc8346 enabled in ~/.ciel. See flow/README.md.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
NAME="${1:?usage: flow/harden.sh NAME [librelane options]}"
shift

# flow/shim/yowasp-yosys runs the native Yosys for tt_tool's port check: YoWASP
# (WebAssembly Yosys) opens every directory in /, and on macOS opening /home
# (the automounter) hangs. LibreLane's own synthesis runs in Docker as in CI.
export PATH="$ROOT/flow/shim:$ROOT/.venv-harden/bin:$PATH"

docker info >/dev/null 2>&1 || { echo "Docker is not running"; exit 1; }
want=$(grep -o "tools-ref: '[0-9a-f]*'" .github/workflows/gds.yaml | head -1 | grep -o "[0-9a-f]\{40\}")
have=$(git -C tt rev-parse HEAD 2>/dev/null || true)
[ "$want" = "$have" ] || { echo "tt/ is at ${have:-nothing}, CI uses $want: git -C tt fetch && git -C tt checkout $want"; exit 1; }

start=$(date +%s)
python tt/tt_tool.py --create-user-config --pdk sky130A
if [ $# -eq 0 ]; then
  python tt/tt_tool.py --harden --pdk sky130A
else
  # same command tt_tool builds, plus the extra options. A new (not --from)
  # run starts from an empty runs/wokwi: LibreLane numbers its steps after any
  # folders already there, so old steps would mix with the new run's.
  if [[ " $* " != *" --from "* ]]; then rm -rf runs/wokwi; mkdir -p runs/wokwi; fi
  python -m librelane --docker-no-tty --dockerized --run-tag wokwi --force-run-dir runs/wokwi \
    src/config_merged.json "$@"
fi
echo "LibreLane finished in $(( ($(date +%s) - start) / 60 )) min"

rm -rf "runs/$NAME"
cp -R runs/wokwi "runs/$NAME"
python3 flow/qor.py "runs/$NAME" --compare runs/local-1 --md "runs/$NAME/qor.md" || true
echo "Run copied to runs/$NAME; report in runs/$NAME/qor.md"

# The CI's two follow-up jobs: Tiny Tapeout precheck and gate-level test.
# Skipped for a partial run (no GDS) or with NO_CHECKS=1.
if [ -z "${NO_CHECKS:-}" ] && [ -d "runs/$NAME/final/gds" ]; then
  flow/check.sh "$NAME"
fi
