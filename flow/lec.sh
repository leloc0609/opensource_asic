#!/usr/bin/env bash
# Formal equivalence checks (LEC) with Yosys's equiv_* passes: each proves that
# two netlists behave the same for every input and state, instead of relying on
# the simulation tests. Flip-flops present in both netlists are matched by
# instance name and cut (Q = input, D = output, see flow/lec_prep.py), so each
# proof is combinational: complete and fast.
#
#   flow/lec.sh scan                 LEC 2: dft/out/netlist.v (synthesized rv32_soc)
#                                    vs src/rv32_soc_scan.v with test = shift = sin = 0
#   flow/lec.sh synth RUN            LEC 3: project.v RTL + scan netlist vs RUN's
#                                    LibreLane synthesis netlist (whole chip)
#   flow/lec.sh place RUN [STEP]     LEC 4: LibreLane synthesis vs post-placement
#                                    netlist (STEP: folder name pattern of the
#                                    netlist to check, default detailedplacement)
#   flow/lec.sh route RUN            LEC 5: post-placement vs final post-route netlist
#   flow/lec.sh pair GOLD GATE       any two flat chip netlists
#
# RUN is a folder under runs/ (e.g. run5-quad). Environment: OUT (default
# runs/RUN/lec/<mode> or flow/lec_out/<mode>), SCAN (scan netlist used by RUN,
# default src/rv32_soc_scan.v) and PROJECT (its project.v, default src/project.v). Cell behaviour comes from the SKY130 Liberty file.
# Exit 0 = equivalent, 1 = not proven (unproven points in the log), 2 = error.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="${PDK_ROOT:-$HOME/.ciel}/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib"
MODE="${1:?usage: flow/lec.sh scan | synth RUN | place RUN [STEP] | route RUN | pair GOLD GATE}"

step() {  # netlist of the LibreLane step whose folder matches $2 in run $1
  local f; f=$(ls -d "$ROOT/runs/$1"/*-"$2" 2>/dev/null | awk -F/ '{print $NF+0, $0}' | sort -n | tail -1 | cut -d' ' -f2-)
  [ -n "$f" ] || { echo "no step *-$2 in runs/$1" >&2; exit 2; }
  ls "$f"/*.nl.v
}

prove() {  # $1 = label, $2 = prep mode, $3 = gold, $4 = gate
  local label="$1"
  python3 "$ROOT/flow/lec_prep.py" "$2" "$3" "$4" "$OUT" || exit 2
  # cell-pin wires (<instance>.<PIN>, made by flatten) are not compare points:
  # repair_timing swaps the inputs of symmetric gates (A<->B), which made them
  # differ by name only. Only nets, flip-flop inputs and outputs are compared.
  python3 - "$OUT/gold.v" "$OUT/gate.v" > "$OUT/pins.txt" <<'PY'
import re, sys
names = set()
for f in sys.argv[1:]:
    for m in re.finditer(r'^\s*sky130_fd_sc_hd__\w+\s+(\\\S+\s|\S+)\s*\((.*?)\);', open(f).read(), re.S | re.M):
        inst = m.group(1).strip().lstrip('\\')
        for pin in re.findall(r'\.(\w+)\s*\(', m.group(2)):
            names.add(f"{inst}.{pin}")
print("\n".join(sorted(names)))
PY
  cat > "$OUT/lec.ys" <<Y
read_liberty -ignore_miss_func $LIB
read_verilog $OUT/gold.v
read_verilog $OUT/gate.v
proc
flatten gold gate
opt -fast gold gate
async2sync gold gate
equiv_make -blacklist $OUT/pins.txt gold gate equiv
hierarchy -top equiv
equiv_simple -seq 4
equiv_induct -seq 4
equiv_status -assert
Y
  if yosys -q -l "$OUT/lec.log" -s "$OUT/lec.ys" >/dev/null 2>&1; then
    echo "$label: EQUIVALENT ($(grep -o 'Found [0-9]* \$equiv cells' "$OUT/lec.log" | tail -1 | awk '{print $2}') compare points)" | tee "$OUT/result.txt"
  else
    { echo "$label: NOT PROVEN, see $OUT/lec.log"
      grep -E "Unproven|unproven|ERROR" "$OUT/lec.log" | tail -12; } | tee "$OUT/result.txt"
    exit 1
  fi
}

case "$MODE" in
scan)
  OUT="${OUT:-$ROOT/flow/lec_out/scan}"; mkdir -p "$OUT"
  prove "LEC 2 (synthesized rv32_soc = scan netlist)" scan \
    "${2:-$ROOT/dft/out/netlist.v}" "${3:-$ROOT/src/rv32_soc_scan.v}" ;;
synth)
  RUN="${2:?RUN}"; OUT="${OUT:-$ROOT/runs/$RUN/lec/synth}"; mkdir -p "$OUT"
  # Gold: project.v as RTL around the frozen scan netlist, flattened like LibreLane does.
  yosys -q -p "read_liberty -lib $LIB; read_verilog -sv ${PROJECT:-$ROOT/src/project.v} ${SCAN:-$ROOT/src/rv32_soc_scan.v}; \
    hierarchy -top tt_um_leloc0609_rv32; proc; flatten; opt_clean; write_verilog -noattr $OUT/gold_flat.v" \
    || { echo "could not flatten project.v + scan netlist"; exit 2; }
  prove "LEC 3 (project.v RTL + scan netlist = LibreLane synthesis, $RUN)" chip \
    "$OUT/gold_flat.v" "$(step "$RUN" yosys-synthesis)" ;;
place)
  RUN="${2:?RUN}"; OUT="${OUT:-$ROOT/runs/$RUN/lec/place}"; mkdir -p "$OUT"
  prove "LEC 4 (LibreLane synthesis = post-placement, $RUN)" chip \
    "$(step "$RUN" yosys-synthesis)" "$(step "$RUN" "${3:-openroad-detailedplacement}")" ;;
route)
  RUN="${2:?RUN}"; OUT="${OUT:-$ROOT/runs/$RUN/lec/route}"; mkdir -p "$OUT"
  prove "LEC 5 (post-placement = post-route, $RUN)" chip \
    "$(step "$RUN" openroad-detailedplacement)" "$(ls "$ROOT/runs/$RUN"/final/nl/*.nl.v)" ;;
pair)
  OUT="${OUT:-$ROOT/flow/lec_out/pair}"; mkdir -p "$OUT"
  prove "LEC (pair)" chip "${2:?GOLD}" "${3:?GATE}" ;;
*) echo "unknown mode $MODE"; exit 2 ;;
esac
