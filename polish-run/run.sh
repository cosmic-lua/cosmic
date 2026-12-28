#!/bin/sh
# Asks for each list in `order` that has no .done yet. Stops when a limit ends a run. Run from the top of the tree:
# sh polish-run/run.sh [NAME...]
# A list is done when at most a quarter of its requests failed: to ask for all of it again costs too much of the limit.
export PATH=/home/claude/.local/bin:$PATH

# Writes the .done of list $1 if its log ends with the summary of such a run.
settle() {
  [ -e polish-run/$1.log ] || return 1
  summary=$(tail -1 polish-run/$1.log)
  counts=$(echo "$summary" | sed -n 's/^polish: .* refused, \([0-9]*\) of \([0-9]*\) requests failed;.*/\1 \2/p')
  [ -n "$counts" ] && [ $((${counts% *} * 4)) -le ${counts#* } ] && echo "$summary" > polish-run/$1.done
}

for n in ${*:-$(cat polish-run/order)}; do
  [ -e polish-run/$n.done ] && continue
  # A run that ended before this one looked at it.
  settle $n && echo "kept $n: $summary" && continue
  bin/cosmic cmd/polish/main.tl ask --via agy --kind comment -o polish-run/$n.jsonl $(cat polish-run/$n.txt) > polish-run/$n.log 2>&1
  tail -1 polish-run/$n.log
  settle $n
  if grep -q "tenth of the weekly limit" polish-run/$n.log; then echo "stopped at the weekly limit in $n"; exit 1; fi
done
