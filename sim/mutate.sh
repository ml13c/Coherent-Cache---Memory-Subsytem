#!/usr/bin/env bash
# mutate.sh: plant each bug from sim/mutants.list, alone, and check that the
# testbench catches it.
#
# Usage: sim/mutate.sh [-n N_REQ] [ID ...]     (default: every ID in the list)
#        sim/mutate.sh -r                       (summary of the last results only)
#
# Each mutant is applied to a scratch copy of rtl/ tb/ sim/ (sim/out/mutants/
# tree_<pid>), never to the repo. It runs tb_top + l1_test at the default WAYS,
# seed 1; a mutant that survives is rerun with seeds 2 and 3, then tb_coh +
# coh_dir_test (two caches, seed 1). The checks that
# fired are read from the log: UVM message IDs ([DATA], [TRAFFIC], [WAY], ...),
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
    grep -E '^Error' "$1" | grep -oE '\[a_[a-z0-9_]+\]' | tr -d '[]'
    grep -E '^ERROR' "$1" | grep -qi 'illegal' && echo illegal_bin
  } | sort | uniq -c | sort -rn | awk '{printf "%s%s x%s", (NR>1?", ":""), $2, $1}'
}

run_one() {
  local id="$1" tree="$2" desc expect line file old new n log status caught="" seed
  desc=$(grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" -v id="$id" '$1==id {print $6; exit}')
  expect=$(grep -vE '^\s*(#|$)' "$LIST" | awk -F"$SEP" -v id="$id" '$1==id {print $2; exit}')

  # Fresh copy of the sources, then every substitution for this ID.
  rm -rf "$tree"; mkdir -p "$tree/sim"
  cp -r "$ROOT/rtl" "$ROOT/tb" "$tree/"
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

  status="survived"
  for seed in 1 2 3; do
    local keep=(); [ "$seed" != 1 ] && keep=(-k)
    "$tree/sim/run.sh" -t tb_top -b "mut_$id" -s "$seed" -p UVM_TESTNAME=l1_test -p "N_REQ=$N_REQ" \
      "${keep[@]+"${keep[@]}"}" > "$OUT/$id.run.txt" 2>&1
    log="$tree/sim/out/mut_$id/seed_$seed.log"
    if grep -qE 'FAIL .*\((compile|elaborate)' "$OUT/$id.run.txt"; then
      status="build_failed"; caught=$(cat "$OUT/$id.run.txt"); break
    fi
    if grep -q '^FAIL' "$OUT/$id.run.txt"; then
      status="killed"; caught="seed $seed: $(classify "$log")"
      cp "$log" "$OUT/$id.log"
      break
    fi
  done
  # Two caches: behavior that only snoops can expose (e.g. an invalid MRU way).
  if [ "$status" = "survived" ]; then
    "$tree/sim/run.sh" -t tb_coh -b "mut_coh_$id" -s 1 -p UVM_TESTNAME=coh_dir_test > "$OUT/$id.run.txt" 2>&1
    log="$tree/sim/out/mut_coh_$id/seed_1.log"
    if grep -qE 'FAIL .*\((compile|elaborate)' "$OUT/$id.run.txt"; then
      status="build_failed"; caught=$(cat "$OUT/$id.run.txt")
    elif grep -q '^FAIL' "$OUT/$id.run.txt"; then
      status="killed"; caught="coh_dir_test: $(classify "$log")"
      cp "$log" "$OUT/$id.log"
    fi
  fi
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
