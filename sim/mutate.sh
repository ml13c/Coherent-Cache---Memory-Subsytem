#!/usr/bin/env bash
# mutate.sh: plant each bug from sim/mutants.list, alone, and check that the
# testbench catches it.
#
# Usage: sim/mutate.sh [-n N_REQ] [ID ...]     (default: every ID in the list)
#        sim/mutate.sh -r                       (summary of the last results only)
#
# Each mutant is applied to a scratch copy of rtl/ tb/ fpga/ sim/ (sim/out/mutants/
# tree_<pid>), never to the repo. For seeds 1, 2, 3 in turn it runs tb_top +
# l1_test (one cache), then tb_coh + coh_test (two caches: directed scenarios,
# then N_REQ random requests per CPU), at the default WAYS, and stops at the
# first failure. Mutants only in files tb_top does not instantiate (snoop_bus,
# coherent_top, perf_counters) skip it. Mutants only in fpga/ (the board demo)
# run tb_board instead, once: it has no random stimulus.
# The checks that fired are read from the log: UVM message IDs ([DATA], [TRAFFIC], [WAY], ...),
# assertion labels ([a_...]), covergroup illegal bins and build failures.
# One result file per mutant goes to sim/out/mutants/results/; the summary
# (sim/out/mutants/summary.txt) covers every result present, so several
# instances can run in parallel on disjoint IDs.

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIST="$ROOT/sim/mutants.list"
OUT="$ROOT/sim/out/mutants"
RES="$OUT/results"
N_REQ=3000
REPORT_ONLY=0

while getopts "n:r" opt; do
  case "$opt" in
    n) N_REQ="$OPTARG" ;;
    r) REPORT_ONLY=1 ;;
    *) sed -n '5,6p' "$0"; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
mkdir -p "$RES"

SEP=' @@ '
field() { awk -F"$SEP" -v n="$2" '{print $n}' <<< "$1"; }
ids_in_list() { grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" '{print $1}' | awk '!seen[$0]++'; }

# Which checks fired, as "NAME xCOUNT, ...", most frequent first.
classify() {
  { grep -E '^UVM_(ERROR|FATAL) [^:]' "$1" | grep -oE '\[[A-Z_]+\]' | tr -d '[]'
    grep -E '^Error' "$1" | grep -oE '\[(a_[a-z0-9_]+|[A-Z]+)\]' | tr -d '[]'
    grep -qE '^Fatal' "$1" && echo fatal
    grep -E '^ERROR' "$1" | grep -qi 'illegal' && echo illegal_bin
  } | sort | uniq -c | sort -rn | awk '{printf "%s%s x%s", (NR>1?", ":""), $2, $1}'
}

run_one() {
  local id="$1" tree="$2" desc expect line file old new n log status caught="" seed
  desc=$(grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" -v id="$id" '$1==id {print $6; exit}')
  expect=$(grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" -v id="$id" '$1==id {print $2; exit}')

  # Fresh copy of the sources, then every substitution for this ID.
  rm -rf "$tree"; mkdir -p "$tree/sim"
  cp -r "$ROOT/rtl" "$ROOT/tb" "$ROOT/fpga" "$tree/"
  find "$ROOT/sim" -maxdepth 1 -type f -exec cp {} "$tree/sim/" \;
  while IFS= read -r line; do
    file=$(field "$line" 3); old=$(field "$line" 4); new=$(field "$line" 5)
    n=$(OLD="$old" perl -0777 -ne '$o=$ENV{OLD}; $o=~s/\\n/\n/g; $c=()=/\Q$o\E/g; print $c' "$tree/$file")
    if [ "$n" != "1" ]; then
      printf '%s\t%s\tERROR\tpattern matched %s times in %s\t%s\n' "$id" "$expect" "$n" "$file" "$desc" > "$RES/$id.txt"
      echo "$id: pattern matched $n times in $file"; return
    fi
    OLD="$old" NEW="$new" perl -0777 -i -pe '$o=$ENV{OLD}; $n=$ENV{NEW}; $o=~s/\\n/\n/g; $n=~s/\\n/\n/g; s/\Q$o\E/$n/' "$tree/$file"
  done < <(grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" -v id="$id" '$1==id')

  # Mutants outside l1_cache cannot affect the single-cache bench.
  local tops=(tb_top tb_coh)
  if ! grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" -v id="$id" '$1==id {print $3}' \
       | grep -qvE '^rtl/(snoop_bus|coherent_top|perf_counters)\.sv$'; then
    tops=(tb_coh)
  fi
  local seeds=(1 2 3)
  if ! grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" -v id="$id" '$1==id {print $3}' | grep -qv '^fpga/'; then
    tops=(tb_board); seeds=(1)
  fi

  status="survived"
  for seed in "${seeds[@]}"; do
    local top build test keep opts
    for top in "${tops[@]}"; do
      opts=(-p "N_REQ=$N_REQ")
      case "$top" in
        tb_top)   build="mut_$id";       test=l1_test ;;
        tb_coh)   build="mut_coh_$id";   test=coh_test ;;
        tb_board) build="mut_board_$id"; test=tb_board; opts=(-u) ;;
      esac
      [ "$top" = tb_board ] || opts+=(-p "UVM_TESTNAME=$test")
      keep=(); [ "$seed" != 1 ] && keep=(-k)
      "$tree/sim/run.sh" -t "$top" -b "$build" -s "$seed" "${opts[@]}" \
        "${keep[@]+"${keep[@]}"}" > "$OUT/$id.run.txt" 2>&1
      log="$tree/sim/out/$build/seed_$seed.log"
      if grep -qE 'FAIL .*\((compile|elaborate)' "$OUT/$id.run.txt"; then
        status="build_failed"; caught=$(cat "$OUT/$id.run.txt"); break 2
      fi
      if grep -q '^FAIL' "$OUT/$id.run.txt"; then
        status="killed"; caught="$test seed $seed: $(classify "$log")"
        cp "$log" "$OUT/$id.log"
        break 2
      fi
    done
  done
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$expect" "$status" "$caught" "$desc" > "$RES/$id.txt"
  echo "$id: $status  $caught"
  rm -rf "$tree"
}

summary() {
  local total=0 kill_exp=0 killed=0 equiv=0 bad=0 id expect status caught desc
  {
    printf '%-4s %-6s %-12s %s\n' ID expect result "caught by / description"
    for id in $(ids_in_list); do
      [ -f "$RES/$id.txt" ] || continue
      IFS=$'\t' read -r id expect status caught desc < "$RES/$id.txt"
      total=$((total + 1))
      printf '%-4s %-6s %-12s %s\n     %s\n' "$id" "$expect" "$status" "$desc" "${caught:--}"
      if [ "$expect" = "equiv" ]; then
        equiv=$((equiv + 1))
        [ "$status" = "survived" ] || { echo "     NOTE: expected equivalent but $status"; }
      else
        kill_exp=$((kill_exp + 1))
        if [ "$status" = "killed" ]; then killed=$((killed + 1)); else bad=$((bad + 1)); fi
      fi
    done
    echo "----------------------------------------"
    echo "Mutants: $total run, $killed/$kill_exp killed, $equiv expected equivalent, $bad not killed"
  } | tee "$OUT/summary.txt"
  [ "$bad" -eq 0 ]
}

if [ "$REPORT_ONLY" -eq 0 ]; then
  ids=("$@")
  [ ${#ids[@]} -gt 0 ] || mapfile -t ids < <(ids_in_list)
  for id in "${ids[@]}"; do
    run_one "$id" "$OUT/tree_$$"
  done
fi
summary
