#!/bin/sh
# Asks for each list in `order` that has no .done yet. Stops when a limit ends a run. Run from the top of the tree:
# sh polish-run/run.sh [NAME...]
# A list is done when at most a quarter of its requests failed: to ask for all of it again costs too much of the limit.
export PATH=/home/claude/.local/bin:$PATH
export GIT_AUTHOR_NAME=Claude GIT_AUTHOR_EMAIL=noreply@anthropic.com GIT_COMMITTER_NAME=Claude GIT_COMMITTER_EMAIL=noreply@anthropic.com
export GIT_TERMINAL_PROMPT=0

# Writes the .done of list $1 if its log ends with the summary of such a run.
settle() {
  [ -e polish-run/$1.log ] || return 1
  summary=$(tail -1 polish-run/$1.log)
  counts=$(echo "$summary" | sed -n 's/^polish: .* refused, \([0-9]*\) of \([0-9]*\) requests failed;.*/\1 \2/p')
  [ -n "$counts" ] && [ $((${counts% *} * 4)) -le ${counts#* } ] && echo "$summary" > polish-run/$1.done
}

# The model's instructions in a version of the tool.
task() { awk '/^local TASK <const>/ { on = 1 } on { print } on && /^\]\]/ { exit }'; }

# Will's budget: `ask` stops when half of the weekly limit is left, where main's stops at a tenth. The five-hour limit
# keeps main's tenth. It fails if the tool has no such line, so that no list runs with another budget.
half_a_week() {
  sed -i 's/if week < LEFT_OVER then return stop("a tenth of the weekly limit is left") end/if week <= 0.5 then return stop("half of the weekly limit is left") end/' cmd/polish/main.tl
  [ "$(grep -c 'if week <= 0.5 then return stop("half of the weekly limit is left") end' cmd/polish/main.tl)" = 1 ]
}

# The tree becomes main's, so that the old texts of the edits are main's. Of this branch only polish-run/, TASK and the
# weekly budget stay.
take_main() {
  main=$1 kept=$(mktemp -d) || return 1
  git show HEAD:cmd/polish/main.tl | task > $kept/task &&
    git merge -q --no-commit -s ours $main > /dev/null &&
    git checkout -q $main -- . &&
    git ls-files | grep -v '^polish-run/' | sort > $kept/here &&
    git ls-tree -r --name-only $main | sort > $kept/main &&
    comm -23 $kept/here $kept/main > $kept/gone &&
    { [ ! -s $kept/gone ] || git rm -q -f --pathspec-from-file=$kept/gone; } &&
    awk -v new=$kept/task '/^local TASK <const>/ { while ((getline line < new) > 0) print line; skip = 1 }
      !skip { print } skip && /^\]\]/ { skip = 0 }' cmd/polish/main.tl > $kept/main.tl &&
    cat $kept/main.tl > cmd/polish/main.tl && half_a_week && git add cmd/polish/main.tl &&
    bin/cosmic check cmd/polish polish-run > $kept/check 2>&1 &&
    git commit -q -m "Merge main into the polish run" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
  took=$?
  [ $took = 0 ] || { [ ! -e $kept/check ] || tail -5 $kept/check; git merge --abort; }
  rm -r $kept
  return $took
}

refresh() {
  git fetch -q origin main || { echo "cannot fetch main; this list keeps the old tree"; return; }
  main=$(git rev-parse FETCH_HEAD)
  git merge-base --is-ancestor $main HEAD && return
  if take_main $main; then echo "took main at $(git rev-parse --short $main)"
  else echo "main at $(git rev-parse --short $main) did not merge; this list keeps the old tree"; fi
}

for n in ${*:-$(cat polish-run/order)}; do
  [ -e polish-run/$n.done ] && continue
  # A run that ended before this one looked at it.
  settle $n && echo "kept $n: $summary" && continue
  refresh
  half_a_week || { echo "cmd/polish/main.tl does not keep half of the weekly limit; not asking"; exit 1; }
  files=
  for f in $(cat polish-run/$n.txt); do [ -e $f ] && files="$files $f"; done
  # With no path, `ask` takes the whole tree.
  if [ -z "$files" ]; then echo "$n: no file is left" | tee polish-run/$n.log | tee polish-run/$n.done; continue; fi
  bin/cosmic cmd/polish/main.tl ask --via agy --kind comment -o polish-run/$n.jsonl $files > polish-run/$n.log 2>&1
  tail -1 polish-run/$n.log
  settle $n
  if grep -q "half of the weekly limit" polish-run/$n.log; then echo "stopped at the weekly limit in $n"; exit 1; fi
done
