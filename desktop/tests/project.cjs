// A person's own project in the tab: `cosmic test` starts its tests as programs of its own, and a file keeps its mode.
const L=require('./lib.cjs'),assert=require('assert'),fs=require('fs');(async()=>{
const d=L.dir+'/project';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d);await t.idle();
const has=async(line,...parts)=>{const said=await t.run(line);for(const part of parts)assert(part.test(said),`${line}: no ${part}`);};
await t.run("mkdir proj; cd proj; echo 'local function test_two() assert(1 + 1 == 2) end' > a_test.tl; echo 'local function test_bad() assert(1 + 1 == 3) end' > b_test.tl");
await has('cosmic test a_test.tl',/1 test passed in 1 module/);
await has('cosmic test; echo "status $?"',/FAIL {2}b_test test_bad/,/1 of 2 tests failed/,/status 1/);
await has('cosmic check',/2 Teal files, 0 to fix/);
await has("echo 'echo ran' > go.sh; chmod 755 go.sh; echo done",/done/);await has('ls -l go.sh',/rwxr-xr-x/);await has('echo more >> go.sh; ls -l go.sh',/rwxr-xr-x/);
await t.p.reload();await t.idle();await has('ls -l proj/go.sh',/rwxr-xr-x/);
console.log('PASS');await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)});
