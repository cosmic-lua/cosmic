import subprocess, sys, collections, math, os
# usage: run.py rounds bindir variant,variant,...  (first variant is the base)
R = int(sys.argv[1]); d = sys.argv[2]; vs = sys.argv[3].split(',')
bins = {v: os.path.join(d, v, 'cosmic') for v in vs}
for b in bins.values(): os.chmod(b, 0o755)
best = collections.defaultdict(lambda: 1e9)
here = os.path.dirname(os.path.abspath(__file__))
for r in range(R):
    for v in (vs if r % 2 == 0 else vs[::-1]):
        out = subprocess.run([bins[v], 'hb.tl'], capture_output=True, text=True, cwd=here)
        if out.returncode: print(v, out.stderr[-500:]); continue
        for l in out.stdout.split('\n'):
            if l:
                k, x = l.split(); best[(v, k)] = min(best[(v, k)], float(x))
cases = sorted({k for _, k in best})
print('variant', *cases, 'geomean')
for v in vs:
    rs = [best[(v, c)] / best[(vs[0], c)] for c in cases]
    print(v, *['%.3f' % x for x in rs], '%.3f' % math.exp(sum(map(math.log, rs)) / len(rs)))
print()
for v in vs:
    print(v, *['%s=%.4f' % (c, best[(v, c)]) for c in cases])
