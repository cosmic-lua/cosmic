#!/bin/sh
# sh desktop/tests/zlanes.sh OUT REPS: each task in a new desktop, SIDE=tools and SIDE=files in turns, two at once, to OUT/results.txt
OUT=$1; REPS=$2; mkdir -p "$OUT"
one() { d="$OUT/$1-$2-$3"; SIDE=$1 OUT=$d MODEL=haiku node desktop/tests/zcompare.cjs "$2" > "$d.log" 2>&1; echo "$1 $3 $(grep -E '^(ok|FAIL)' "$d.log" || echo "FAIL $2 no result: $(tail -1 "$d.log")")" >> "$OUT/results.txt"; }
for r in $(seq "$REPS"); do for t in line sides unsaved find tidy ends comes moved; do one tools $t $r & one files $t $r & wait; done; done
sort "$OUT/results.txt"
