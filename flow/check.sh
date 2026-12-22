#!/usr/bin/env bash
# The two checks the CI runs after the GDS, on a local run in runs/NAME:
#
#   flow/check.sh NAME            # precheck + gate-level test
#   flow/check.sh NAME precheck   # only the Tiny Tapeout precheck
#   flow/check.sh NAME gl         # only the gate-level test
#
# 1. tt_submission: runs/NAME/tt_submission gets the files the CI's
#    "tt_submission" artifact holds and the checks read: GDS, LEF, powered
#    netlist (pnl), pdk.json.
# 2. Precheck (tt/precheck/precheck.py, as the CI precheck job): DRC in magic
#    and KLayout, pin and boundary checks, at the PDK version the CI precheck
#    pins (sky130A 0536d02d, fetched next to the hardening PDK in ~/.ciel).
#    Python runs natively in .venv-precheck; magic and klayout run in the
#    LibreLane image through flow/shim-docker; yowasp-yosys (Verilog syntax
#    check) is the native Yosys through flow/shim. Reports: runs/NAME/precheck/.
# 3. GL test (as the CI gl_test job): the cocotb tests on the powered
#    netlist with the sky130 cell models (GATES=yes), iverilog 13.0.
#    Results: runs/NAME/gl_test/.
#
# Exit status is non-zero if a check fails; both run either way.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
NAME="${1:?usage: flow/check.sh NAME [precheck|gl]}"
WHAT="${2:-all}"
RUN="$ROOT/runs/$NAME"
TOP=$(grep -o 'top_module: *"[^"]*"' info.yaml | grep -o '"[^"]*"' | tr -d '"')
# Pinned in tt-gds-action/precheck@ttsky27a (action.yml) for sky130A:
PRECHECK_PDK_VERSION=0536d02d875c8f67dd7cca3902ac457e62f20005
CIEL="$HOME/.ciel"

[ -f "$RUN/final/gds/$TOP.gds" ] || { echo "no GDS in $RUN/final/gds"; exit 1; }

# 1. tt_submission
# pdk.json is written by tt_tool --harden only; a run made with harden.sh --to/--from
# (LibreLane called directly) has none, so derive it from LibreLane's resolved config.
if [ ! -f "$RUN/pdk.json" ]; then
  python3 - "$RUN" <<'EOF'
import json, os, sys
run = sys.argv[1]; c = json.load(open(f"{run}/resolved.json"))
json.dump({"FLOW_NAME": "LibreLane", "FLOW_VERSION": "3.0.17", "PDK": c["PDK"],
           "PDK_SOURCE": "open_pdks", "PDK_VERSION": os.path.basename(c["PDK_ROOT"].rstrip("/"))},
          open(f"{run}/pdk.json", "w"), indent=2)
EOF
  echo "pdk.json was missing: written from resolved.json"
fi
SUB="$RUN/tt_submission"
rm -rf "$SUB"; mkdir -p "$SUB"
cp "$RUN/final/gds/$TOP.gds" "$RUN/final/lef/$TOP.lef" "$RUN/pdk.json" "$SUB/"
cp "$RUN/final/pnl/$TOP.pnl.v" "$SUB/$TOP.v"
HARDEN_PDK_VERSION=$(python3 -c "import json;print(json.load(open('$RUN/pdk.json'))['PDK_VERSION'])")

status=0
summary=()

# 2. Precheck
if [ "$WHAT" = all ] || [ "$WHAT" = precheck ]; then
  docker info >/dev/null 2>&1 || { echo "Docker is not running"; exit 1; }
  PDK_DIR="$CIEL/ciel/sky130/versions/$PRECHECK_PDK_VERSION"
  [ -d "$PDK_DIR/sky130A" ] || .venv/bin/ciel fetch --pdk-family sky130 -l sky130_fd_sc_hd "$PRECHECK_PDK_VERSION"
  echo "== Precheck (sky130A $PRECHECK_PDK_VERSION)"
  # clear old reports but keep the folder and its tracked .gitignore
  find tt/precheck/reports -mindepth 1 ! -name .gitignore -delete 2>/dev/null; mkdir -p tt/precheck/reports
  ( cd tt/precheck &&
    PATH="$ROOT/flow/shim-docker:$ROOT/flow/shim:$PATH" PDK_ROOT="$PDK_DIR" PDK=sky130A \
      "$ROOT/.venv-precheck/bin/python" precheck.py --gds "$SUB/$TOP.gds" --tech sky130A ) \
    2>&1 | tee "$RUN/precheck.log"
  rc=${PIPESTATUS[0]}
  rm -rf "$RUN/precheck"; cp -R tt/precheck/reports "$RUN/precheck"; rm -f "$RUN/precheck/.gitignore"
  if [ -f "$RUN/precheck/results.md" ]; then cat "$RUN/precheck/results.md"; fi
  if [ "$rc" -eq 0 ]; then summary+=("precheck: pass"); else summary+=("precheck: FAIL (see $RUN/precheck)"); status=1; fi
fi

# 3. Gate-level test
if [ "$WHAT" = all ] || [ "$WHAT" = gl ]; then
  echo "== Gate-level test (sky130A $HARDEN_PDK_VERSION cell models)"
  GL_PDK="$CIEL/ciel/sky130/versions/$HARDEN_PDK_VERSION"
  cp "$SUB/$TOP.v" test/gate_level_netlist.v
  ( export PATH="$ROOT/.venv/bin:$PATH" PDK_ROOT="$GL_PDK"
    cd test && rm -f tb.vcd tb.fst results.xml && make clean >/dev/null && GATES=yes make ) 2>&1 | tee "$RUN/gl_test.log"
  rm -rf "$RUN/gl_test"; mkdir -p "$RUN/gl_test"
  cp test/results.xml test/tb.fst "$RUN/gl_test/" 2>/dev/null
  # make succeeds even when tests fail: read results.xml, as the CI does
  if [ -f test/results.xml ] && "$ROOT/.venv/bin/python" -m cocotb_tools.check_results test/results.xml; then
    summary+=("GL test: pass ($(grep -o '<testcase' test/results.xml | wc -l | tr -d ' ') tests)")
  else
    summary+=("GL test: FAIL (see $RUN/gl_test.log)"); status=1
  fi
fi

echo; printf '%s\n' "${summary[@]}" | tee "$RUN/checks.txt"
exit $status
