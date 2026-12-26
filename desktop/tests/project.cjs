// A person's own project in the tab: `cosmic test` starts its tests as programs of its own, and a file keeps its mode.
const L=require('./lib.cjs'),assert=require('assert'),fs=require('fs');(async()=>{
const d=L.dir+'/project';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d);await t.idle();
const has=async(line,...parts)=>{const said=await t.run(line);for(const part of parts)assert(part.test(said),`${line}: no ${part}`);};
await t.run("mkdir proj; cd proj; echo 'local function test_two() assert(1 + 1 == 2) end' > a_test.tl; echo 'local function test_bad() assert(1 + 1 == 3) end' > b_test.tl");
await has('cosmic test a_test.tl',/1 test passed in 1 module/);
await has('cosmic test; echo "status $?"',/FAIL {2}b_test test_bad/,/1 of 2 tests failed/,/status 1/);
await has('grep local a_test.tl > g.txt; wc -c < g.txt; wc -c < a_test.tl; rm g.txt',/\n(\d+)\n\1\n/);
await has('cosmic check',/2 Teal files, 0 to fix/);
await has("echo 'echo ran' > go.sh; chmod 755 go.sh; echo done",/done/);await has('ls -l go.sh',/rwxr-xr-x/);await has('echo more >> go.sh; ls -l go.sh',/rwxr-xr-x/);
// What a build left goes to the person's next one, and to none that an agent starts.
await has('cosmic test a_test.tl',/0 ran, 1 stood/);
const theirs=await t.p.evaluate(async()=>{const mine=tab.kernel.built;let text='';const one=tab.kernel.start(['test','a_test.tl'],{inside:true,guarded:true,env:{PWD:'/home/tab/proj'},out:bytes=>{text+=new TextDecoder().decode(bytes);}});await one.done;return `${tab.kernel.built===mine} ${text}`;});
assert(/^true [^]*1 ran, 0 stood/.test(theirs),theirs);
// A file keeps its number and its time from one command to the next, until it changes.
const about=async()=>(await t.run("stat -c 'is %i %Y %y %z' go.sh")).match(/^is .*/m)[0],was=await about();await t.p.waitForTimeout(50);assert.equal(await about(),was);await t.run('chmod 700 go.sh');assert.notEqual(await about(),was);await t.run('chmod 755 go.sh');
await t.p.reload();await t.idle();await has('ls -l proj/go.sh',/rwxr-xr-x/);
// A mode comes back with an undo, and what another program writes does not take one away.
const see=path=>t.p.evaluate(async path=>{await tab.kernel.saving;const f=(await tab.cosmic('files')).files.find(f=>f.path===path);return f&&(f.mode??null);},path),put=(...a)=>t.p.evaluate(([path,text,mode,inside])=>tab.kernel.change([[path,new Blob([text]),mode]],[],{inside}).then(()=>{}),a);
await put('s.sh','mine',0o755,false);await put('s.sh','theirs',0o644,true);assert.equal(await see('s.sh'),0o644);await t.p.evaluate(()=>tab.kernel.undo('s.sh'));assert.equal(await see('s.sh'),0o755);
await put('x.sh','theirs',0o644,true);await t.run('chmod 755 ~/x.sh');assert.equal(await see('x.sh'),0o755);
await t.run('echo a > log');await t.type('sh -c "for i in 1 2 3 4 5 6 7 8; do echo b >> log; sleep 0.3; done"');await t.p.waitForTimeout(700);await put('proj/log','a\nb\n',0o755,false);await t.idle();assert.equal(await see('proj/log'),0o755);
console.log('PASS');await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)});
