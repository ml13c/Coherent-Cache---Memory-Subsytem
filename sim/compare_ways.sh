#!/usr/bin/env bash
# compare_ways.sh: WAYS=1 vs WAYS=2 on identical stimulus, from regression logs.
# Usage: sim/compare_ways.sh [config]   (default: l1; reads sim/out/<config>_w1 and _w2)
# The stimulus depends only on the seed, so seed N drives the same requests at both
# widths. Compares the random phase's eviction misses (misses that replace a valid
# line: conflict and capacity) and the whole run's memory reads.
# Prints PROBLEM and exits 1 if WAYS=2 does not reduce eviction misses on a seed.

set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CFG="${1:-l1}"
W1="$ROOT/sim/out/${CFG}_w1" W2="$ROOT/sim/out/${CFG}_w2"
bad=0

# evictions (random phase) and mem_reads (run) from one log
stats() {
  local ev rd
  ev=$(grep '^STATS random:' "$1" | sed -E 's/.*clean_evict=([0-9]+) dirty_evict=([0-9]+).*/\1 \2/' | awk '{print $1+$2}')
  rd=$(grep '^STATS run:' "$1" | sed -E 's/.*mem_reads=([0-9]+).*/\1/')
  echo "$ev $rd"
}

printf '%-6s %16s %16s %10s %14s %14s %10s\n' seed evict_misses_w1 evict_misses_w2 change mem_reads_w1 mem_reads_w2 change
n=0
for log1 in "$W1"/seed_*.log; do
  seed=$(basename "$log1" .log); seed=${seed#seed_}
  [[ "$seed" =~ ^[0-9]+$ ]] || continue   # skip xsim's seed_N_PID.backup.log copies
  n=$((n + 1))
  log2="$W2/seed_$seed.log"
  [ -f "$log2" ] || { echo "missing $log2" >&2; exit 2; }
  grep -q 'TEST PASSED' "$log1" && grep -q 'TEST PASSED' "$log2" || { echo "seed $seed: a run did not pass" >&2; exit 2; }
  read -r e1 r1 <<< "$(stats "$log1")"
  read -r e2 r2 <<< "$(stats "$log2")"
  flag=""
  [ "$e2" -ge "$e1" ] && { flag="  PROBLEM: WAYS=2 did not reduce eviction misses"; bad=1; }
  printf '%-6s %16d %16d %9.1f%% %14d %14d %9.1f%%%s\n' "$seed" "$e1" "$e2" \
    "$(awk "BEGIN{print 100*($e2-$e1)/$e1}")" "$r1" "$r2" "$(awk "BEGIN{print 100*($r2-$r1)/$r1}")" "$flag"
done
[ "$n" -gt 0 ] || { echo "no logs in $W1; run sim/regress.sh first" >&2; exit 2; }
exit $bad
