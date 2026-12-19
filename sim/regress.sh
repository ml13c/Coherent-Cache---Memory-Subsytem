#!/usr/bin/env bash
# regress.sh: run every build x seed in a regression list and summarize.
# Usage: sim/regress.sh [list]   (default: sim/regress.list)
# Each build compiles once; later seeds reuse it. Exits 0 only if every run passes.
# Afterwards, functional coverage of every UVM build (tops tb_top and tb_coh) is
# merged with xcrg, one merge per top and define set (each top has its own
# covergroups; WAYS=1 and WAYS=2 have different bins), into
# sim/out/coverage/<top>_<defines>/, and the merged score is printed.

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIST="${1:-$ROOT/sim/regress.list}"
pass=0 fail=0 failed=()
declare -A cov_args   # define set -> xcrg arguments for every passing UVM run

while read -r build top defines seeds plusargs; do
  case "$build" in ''|\#*) continue ;; esac

  args=(-t "$top" -b "$build")
  uvm=0; case "$top" in tb_top|tb_coh) uvm=1; args+=(-c) ;; tb_board) args+=(-u) ;; esac
  [ "$defines"  != "-" ] && for d in ${defines//,/ };  do args+=(-d "$d"); done
  [ "$plusargs" != "-" ] && for p in ${plusargs//,/ }; do args+=(-p "$p"); done

  keep=()
  for s in ${seeds//,/ }; do
    if "$ROOT/sim/run.sh" "${args[@]}" -s "$s" "${keep[@]+"${keep[@]}"}"; then
      pass=$((pass + 1))
      if [ "$uvm" -eq 1 ]; then
        cov_args["$top $defines"]+=" -cov_db_dir ../../$build/covdb -cov_db_name seed_$s"
      fi
    else
      fail=$((fail + 1)); failed+=("$build seed=$s")
    fi
    keep=(-k)
  done
done < "$LIST"

XCRG="xcrg"
command -v xcrg >/dev/null 2>&1 || XCRG="xcrg.bat"
command -v "$XCRG" >/dev/null 2>&1 || XCRG="/c/AMDDesignTools/2025.2/Vivado/bin/xcrg.bat"
cov_lines=()
for key in "${!cov_args[@]}"; do
  dir="$ROOT/sim/out/coverage/${key//[^A-Za-z0-9_]/_}"
  rm -rf "$dir"; mkdir -p "$dir"
  # Relative paths (../../<build>): run from inside the merge directory.
  ( cd "$dir" && "$XCRG" ${cov_args[$key]} -merge_dir . -merge_db_name merged \
      -report_dir report -report_format text -log xcrg.log >/dev/null 2>&1 )
  rpt="$dir/report/functionalCoverageReport/xcrg_func_cov_report.txt"
  score=$(grep -m1 'Coverage Score' "$rpt" 2>/dev/null | sed -E 's/.*:, *//; s/[[:space:]]+$//')
  cov_lines+=("Coverage ($key): ${score:-no report} (sim/out/coverage/${key//[^A-Za-z0-9_]/_}/report)")
done

echo "----------------------------------------"
for l in "${cov_lines[@]+"${cov_lines[@]}"}"; do echo "$l"; done
echo "Regression: $pass passed, $fail failed"
for f in "${failed[@]+"${failed[@]}"}"; do echo "  FAILED: $f"; done
[ "$fail" -eq 0 ]
