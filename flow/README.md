# Hardening-run reports

`flow/qor.py` prints the quality of results (QoR) after each step of a finished
LibreLane run, and a final summary that can be compared with other runs.

```sh
gh run download <run-id> -n <gds artifact> -D runs/ci-run4   # or copy a local run
python3 flow/qor.py runs/ci-run4 --compare runs/ci-run3 --md runs/ci-run4/qor.md
```

Each LibreLane step writes `state_in.json`, `state_out.json` (metrics) and
`runtime.txt` in its own folder. LibreLane copies every metric forward, so the
report shows a value only in the row of the step that changed it. Columns: cells
(without fill and tap), utilisation, repair buffers added (and how many were for
hold), wire length, worst setup slack in the typical and slow corners, worst hold
slack, setup violations, and DRC errors. `--all` lists every step.

Things to know when reading it:

- The timing checks during placement and routing (`stamidpnr`) measure only the
  typical corner. The slow corner, where run 3 failed, is measured before layout
  (step 12) and at sign-off (step 55) only.
- Hold before clock-tree synthesis (step 31) uses ideal clocks; ignore it.
- If the run has `final/nl/`, the report also counts what the hold-fix buffers
  drive. In run 3, 748 of 1,058 drive the scan-mux shift inputs: the short
  flip-flop-to-flip-flop shift paths.

# Hardening on this machine

`flow/harden.sh NAME` runs the same hardening as the CI `gds` job (LibreLane
3.0.17 in Docker, tt-support-tools at the pinned commit), copies the run to
`runs/NAME`, writes `runs/NAME/qor.md`, then runs `flow/check.sh NAME`.

`flow/check.sh NAME [precheck|gl]` runs the CI's two follow-up jobs on a run:

| Check | What runs | Output |
|---|---|---|
| Precheck | `tt/precheck/precheck.py`: magic and KLayout DRC, pin, boundary, layer and Verilog checks, on sky130A `0536d02d` (the version the CI precheck pins) | `runs/NAME/precheck/results.md` |
| GL test | the cocotb tests on the powered netlist (`GATES=yes`), sky130 cell models of the hardening PDK, iverilog 13.0 | `runs/NAME/gl_test.log`, `runs/NAME/gl_test/` |

The result is in `runs/NAME/checks.txt`; the exit status is non-zero if a check
fails.

How it runs on macOS:

- The precheck's Python runs natively in `.venv-precheck` (Python 3.12,
  `pip install -r tt/precheck/requirements.txt`), because gdstk has no Linux
  arm64 build.
- `magic` and `klayout` come from `flow/shim-docker`: each call runs that tool in
  the LibreLane image, with `$HOME` and the macOS temp folders mounted at their
  own paths. Versions: magic 8.3.623, KLayout 0.30.7 (the CI's Nix shell has
  similar but not identical versions).
- `yowasp-yosys` comes from `flow/shim`, which runs the native Yosys (YoWASP
  hangs on macOS when it opens `/home`).
- The precheck PDK is fetched with
  `.venv/bin/ciel fetch --pdk-family sky130 -l sky130_fd_sc_hd 0536d02d875c8f67dd7cca3902ac457e62f20005`
  (764 MB). It is not enabled, so the hardening PDK (`8afc8346`) stays active.

Docker Desktop needs VirtioFS file sharing (Settings, General), with your home
folder shared: gRPC FUSE stopped the engine during detailed routing.
