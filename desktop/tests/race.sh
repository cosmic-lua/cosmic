export NODE_OPTIONS="-r $PWD/desktop/tests/chrome.cjs"
old=/tmp/old; mkdir -p $old/cmd/cosmic/static; cp -r desktop $old/; cp -r cmd/cosmic/static/desktop $old/cmd/cosmic/static/; cp -r cmd/cosmic/tabos $old/cmd/cosmic/; rm $old/cmd/cosmic/static/desktop/host.mjs; cp desktop/tests/old-host.mjs $old/cmd/cosmic/static/desktop/host.mjs; cp desktop/tests/old-worker.js $old/cmd/cosmic/static/desktop/worker.js
one() { TREE=$1 MS=$2 node $1/desktop/tests/race.cjs /tmp/r$3 81$3 2>&1 | grep -v '^console'; }
for k in 1 2 3; do one $old 90000 1$k; one $PWD 150000 2$k; done
