#!/bin/sh
# Asks for each list in `order` that has no .done yet. Stops when a limit ends a run. Run from the top of the tree:
# sh polish-run/run.sh [NAME...]
export PATH=/home/claude/.local/bin:$PATH
for n in ${*:-$(cat polish-run/order)}; do
  [ -e polish-run/$n.done ] && continue
  bin/cosmic cmd/polish/main.tl ask --via agy --kind comment -o polish-run/$n.jsonl $(cat polish-run/$n.txt) > polish-run/$n.log 2>&1
  code=$?
  tail -1 polish-run/$n.log
  if grep -q "tenth of the weekly limit" polish-run/$n.log; then echo "stopped at the weekly limit in $n"; exit 1; fi
  [ $code = 0 ] && tail -1 polish-run/$n.log > polish-run/$n.done
done
