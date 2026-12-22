#!/bin/bash
# Seatbelt: one allow rule with many parameterized filters. Which sizes compile, OR or AND, and timing.
set -u
D=$(realpath $(mktemp -d))
now() { python3 -c 'import time;print(time.time())'; }
mkdir -p $D/f; for i in $(seq 1 4000); do echo x$i > $D/f/f-$i; done
head='(version 1)\n(deny default)\n(import "system.sb")\n(allow file-read-metadata)\n(allow process-exec (literal "/bin/cat"))\n'
# one rule of n filters, chunked into rules of at most c filters; form = plain | any
run() { n=$1; c=$2; form=$3; P=$D/p-$n-$c-$form.sb; ARGS=(); printf "$head" > $P
  i=1; while [ $i -le $n ]; do
    if [ $form = any ]; then printf '(allow file-read* (require-any' >> $P; else printf '(allow file-read*' >> $P; fi
    j=0; while [ $j -lt $c ] && [ $i -le $n ]; do printf ' (literal (param "P%d"))' $i >> $P; ARGS+=(-D "P$i=$D/f/f-$i"); i=$((i+1)); j=$((j+1)); done
    if [ $form = any ]; then echo '))' >> $P; else echo ')' >> $P; fi
  done
  t0=$(now); out=$(sandbox-exec "${ARGS[@]}" -f $P /bin/cat $D/f/f-1 $D/f/f-$n 2>&1); r=$?; t1=$(now)
  sandbox-exec "${ARGS[@]}" -f $P /bin/cat /etc/hosts >/dev/null 2>&1; u=$?
  echo "n=$n chunk=$c form=$form rc=$r ungranted_rc=$u t=$(python3 -c "print(round($t1-$t0,3))") out=$(echo $out | tr '\n' ' ' | cut -c1-120)"
}
for c in 2 10 64 100 128 255 256 500 1000 4000; do run 4000 $c plain; done
for c in 2 100 256 4000; do run 4000 $c any; done
run 2 2 plain
