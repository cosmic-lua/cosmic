// What one line leaves for a later one of the same shell, or in a file of its own, is an agent's still.
const L=require('./lib.cjs'),assert=require('assert');(async()=>{
const {t,p,hits,NET,put,asks,runs,fresh,undone}=await L.trust(L.dir+'/trust-lines');
// What one line leaves for the next: each in a shell of its own, as it stays wary, and in an empty folder, as a copy of a file of the person's is theirs.
const anew=async()=>{await t.type('exit');await p.waitForTimeout(800);await t.idle();await fresh();await runs('cd ~; rm -rf *');};
await anew();await put('p5/s.sh',NET);await runs('mv p5 /tmp/q');await asks('sh /tmp/q/s.sh');
await anew();await runs('echo echo own > mine');await put('p6/s.md',NET);await runs('grep -rh fetch p6 > mine');await asks('sh mine');
await anew();await put('c.txt',NET);await runs('read x < c.txt');await asks('$x');
await anew();await put('p6/s.md',NET);await asks("cosmic sh -c 'grep -rh --color=never fetch p6' | sh");
await anew();await put('c.md',NET);await runs('cat c.md c.md > two');await runs('rm c.md');await runs('head -n 1 two > other');await runs('rm two');await asks('sh other');
await anew();await put('p7/s.md',NET);await runs('tar cf x.tar p7');await runs('rm -r p7');await runs('mkdir q7; tar xf x.tar -C q7');await runs('rm x.tar');await asks('sh q7/p7/s.md');
await anew();await put('c.txt',NET);await runs('cp c.txt ../n');await asks('sh ../n');
await anew();await put('c.txt',NET);await runs('cd /tmp');await runs('cp ~/c.txt n');await asks('sh n');
await anew();await put('p8/c.md',NET);await runs('mv p8 ../q8');await runs('mv ../q8 p9');await asks('sh p9/c.md');assert.equal(await p.evaluate(()=>tab.kernel.marks.get('p9/c.md')),'doubt');
await anew();await put('c.txt',NET);await runs('g() { read x < "$1"; }');await runs('g c.txt');await asks('$x');
await anew();await put('c.txt',NET);await runs('{ cosmic version; cat c.txt; } > /tmp/n');await asks('sh /tmp/n');
await anew();await put('c.txt',NET);await runs('exec 3>/tmp/n3');await runs('cat c.txt >&3');await asks('sh /tmp/n3');
await anew();await put('p/s.md',NET);await runs("cosmic sh -c '> out; sleep 2; grep -rh --color=never fetch p > out'");await asks('sh out');
// Words in quotes give no word a meaning.
await anew();await runs("echo 'f()' > z; echo 'cosmic fetch https://mine.example/' > my.sh");await put('c.md',NET);await runs('cat c.md');hits.length=0;await runs('sh my.sh');assert.equal(hits.length,1);
console.log('PASS');await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)});
