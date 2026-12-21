#!/bin/bash
# Times sandbox-exec with N literal grants passed as parameters vs inlined.
set -u
D=$(realpath $(mktemp -d))
now() { python3 -c 'import time;print(time.time())'; }
for n in 1000 4000; do
  mkdir -p $D/$n
  P=$D/p-$n.sb; I=$D/i-$n.sb; ARGS=()
  printf '(version 1)\n(deny default)\n(import "system.sb")\n(allow file-read-metadata)\n(allow process-exec (literal "/bin/cat"))\n' | tee $P > $I
  for i in $(seq 1 $n); do
    f=$D/$n/f-$i; echo x > $f
    echo "(allow file-read* (literal (param \"PATH_$i\")))" >> $P
    echo "(allow file-read* (literal \"$f\"))" >> $I
    ARGS+=(-D "PATH_$i=$f")
  done
  t0=$(now); sandbox-exec "${ARGS[@]}" -f $P /bin/cat $D/$n/f-$n >/dev/null; r1=$?
  t1=$(now); sandbox-exec -f $I /bin/cat $D/$n/f-$n >/dev/null; r2=$?
  t2=$(now)
  python3 -c "print('n=$n params', round($t1-$t0,3), 's rc=$r1; inline', round($t2-$t1,3), 's rc=$r2')"
done
n=4000; P=$D/one.sb; ARGS=()
printf '(version 1)\n(deny default)\n(import "system.sb")\n(allow file-read-metadata)\n(allow process-exec (literal "/bin/cat"))\n(allow file-read*' > $P
for i in $(seq 1 $n); do printf ' (literal (param "PATH_%d"))' $i >> $P; ARGS+=(-D "PATH_$i=$D/$n/f-$i"); done
echo ')' >> $P
t0=$(now); sandbox-exec "${ARGS[@]}" -f $P /bin/cat $D/$n/f-$n; r=$?; t1=$(now); sandbox-exec "${ARGS[@]}" -f $P /bin/cat /etc/hosts >/dev/null; echo "ungranted rc=$?"
python3 -c "print('n=4000 one rule params', round($t1-$t0,3), 's rc=$r')"
