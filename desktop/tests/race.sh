export NODE_OPTIONS="-r $PWD/desktop/tests/chrome.cjs"
old=/tmp/old; mkdir -p $old/cmd/cosmic/static; cp -r desktop $old/; cp -r cmd/cosmic/static/desktop $old/cmd/cosmic/static/; cp -r cmd/cosmic/tabos $old/cmd/cosmic/; rm $old/cmd/cosmic/static/desktop/host.mjs; cp core/wasm/host.mjs $old/cmd/cosmic/static/desktop/host.mjs; cp desktop/tests/old-app.js $old/cmd/cosmic/static/desktop/app.js
one() { TREE=$1 MS=$2 node $1/desktop/tests/race.cjs /tmp/r$3 81$3 2>&1 | grep -v '^console'; }
echo alone; one $old 90000 10; one $PWD 90000 11
echo together; for i in 20 21 22; do one $old 150000 $i & one $PWD 150000 $((i+10)) & done; wait
