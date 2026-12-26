// Windows that were closed: what held something of its own stays in /dev/windows, and comes back.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/closed';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();
const open=()=>p.evaluate(()=>tab.desk.windows().map(w=>[w.id,w.key])),id=async key=>(await open()).find(one=>one[1]===key)?.[0],closes=key=>p.evaluate(key=>tab.desk.windows().find(w=>w.key===key).shut(),key);
const run=async line=>{await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.main)));await p.locator('.window.first .live input').focus();return (await t.run(line)).replace(/^.*\n/,'').replace(/\s*~ \$ $/,'');},wait=ms=>p.waitForTimeout(ms);
// One that only shows a file leaves nothing, and neither does a terminal in which nobody did anything.
await p.evaluate(()=>tab.kernel.write('a.txt',new TextEncoder().encode('saved')));await p.evaluate(()=>tab.edit('a.txt'));await p.evaluate(()=>tab.open('files')).catch(()=>{});await closes('edit a.txt');
await run('open terminal');await wait(1500);await closes('terminal 2');await wait(300);
assert.equal(await p.evaluate(()=>tab.desk.closed.size),0);
// A text that is not saved is kept as it was, beside the file.
await p.evaluate(()=>tab.edit('a.txt'));await p.locator('textarea[data-path="a.txt"]').fill('the heron waits, sk-or-v1-0123456789abcdef0123');const text=await id('edit a.txt');await closes('edit a.txt');await wait(500);
assert.match(await run(`cat /dev/windows/${text}/ctl`),/"title":"a.txt".*"open":false/);assert.match(await run(`cat /dev/windows/${text}/body`),/heron waits, /);assert(!/0123456789abcdef0123/.test(await run(`cat /dev/windows/${text}/body`)));
assert.match(await run(`echo front > /dev/windows/${text}/ctl`),new RegExp(`open ${text} brings it back`));
// So is a terminal, over a reload too.
await run('open terminal');await wait(1500);const two=await p.evaluate(()=>tab.desk.windows().find(w=>w.terminal&&!w.main).id);
await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),two);await p.locator('.window.front .live input').fill('echo otter-$((40+2))');await p.keyboard.press('Enter');await wait(1200);
await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).shut(),two);await wait(800);await p.reload();await t.idle();await wait(500);
assert.equal((await run('grep -l otter-42 /dev/windows/*/body')).match(/[a-z]\w{3}(?=\/body)/g).includes(two),true);
await run(`open ${two}`);await wait(1200);assert((await open()).some(one=>one[0]===two));assert.match(await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).body.innerText,two),/otter-42/);
await run(`open ${text}`);await wait(1200);assert.equal(await id('edit a.txt'),text);assert.match(await p.locator('textarea[data-path="a.txt"]').inputValue(),/heron waits, sk-or/);assert.equal(await p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('a.txt'))),'saved');
assert.equal(await p.evaluate(()=>tab.desk.closed.size),0);
// Removed, it is gone for good, whether it was open or closed; the first terminal stays.
await closes('edit a.txt');await wait(400);await run(`rm -r /dev/windows/${text}`);await wait(400);await run(`rm -r /dev/windows/${two}`);await wait(400);
assert.equal(await p.evaluate(()=>tab.desk.closed.size),0);assert(!(await open()).some(one=>one[0]===two));const main=await id('terminal 1');assert.deepEqual((await run('echo at: $(ls /dev/windows)')).match(/at: (.*)/)[1].split(' ').sort(),(await open()).map(one=>one[0]).sort());
assert.match(await run(`rm -r /dev/windows/${main}`),/the first terminal stays/);assert((await run('ls /dev/windows')).includes(main));
assert.equal(await p.evaluate(async()=>(await tab.cosmic('files')).files.filter(one=>/share\/windows/.test(one.path)).length),0);
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
