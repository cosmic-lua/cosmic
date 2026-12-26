// What the desktop measures of itself: that it is there, in SQL, and that nothing of the person's is in it.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/measure';fs.rmSync(d,{recursive:true,force:true});let t=await L.open(d),{p}=t;await t.idle();
const ask=sql=>p.evaluate(async sql=>{const agent=tab.kernel.hand();try{return (await agent.act('measure',{sql})).rows;}finally{agent.end();}},sql);
// A file, a line and a program with words that are to stay out.
await t.run('echo zebra-secret > zebra.txt; cosmic --version; cosmic zebra-verb');
await t.run('open zebra.txt');await p.waitForFunction(()=>document.querySelectorAll('.window').length>1);
await p.locator('.live input').first().focus();await t.type('open files');await p.waitForFunction(()=>document.querySelector('.app')?.innerText.includes('zebra.txt'));
await p.evaluate(()=>{setTimeout(()=>{const end=performance.now()+120;while(performance.now()<end);throw new TypeError('zebra went wrong');},0);});await p.waitForTimeout(500);
const [start]=await ask("SELECT ms, more->>'node' AS node, more->>'first' AS first FROM event WHERE kind = 'start'");
assert(start.ms>start.node&&start.node>0,JSON.stringify(start));
const ran=await ask("SELECT name, ms, more->>'status' AS status, more->>'memory' AS memory, more->>'started' AS started FROM event WHERE kind = 'program' ORDER BY id");
assert(ran.some(one=>one.name==='--version'||one.name==='other'&&one.status===0),JSON.stringify(ran));assert(ran.every(one=>one.started<=one.ms&&(one.status===130||one.memory>1e6)),JSON.stringify(ran));
assert(ran.some(one=>one.name==='other'&&one.status!==0),JSON.stringify(ran));
assert.equal((await ask("SELECT count(*) AS n FROM event WHERE kind = 'frame' AND ms > 100"))[0].n>0,true);
const kinds=(await ask('SELECT DISTINCT kind FROM summary')).map(one=>one.kind);
for(const kind of ['start','ask','node','program','app','draw','frame','call'])assert(kinds.includes(kind),`${kind}: ${kinds}`);
// The rows of both tables, whole.
const all=JSON.stringify([await ask('SELECT * FROM event'),await ask('SELECT * FROM time')]);assert(!/zebra/i.test(all),all.slice(0,3000));
// A person asks in the terminal, and what an app may not change stays.
assert.match(await t.run('desk measure'),/"rows"[^]*"kind"/);assert.match(await t.run(`desk measure sql='DELETE FROM event'`),/not authorized/i);
// What the page had not handed on is there after it is loaded again, with the start it belongs to.
await p.evaluate(()=>{setTimeout(()=>{throw new RangeError('later');},0);});await p.waitForTimeout(100);await p.reload();await t.idle();
await p.waitForTimeout(300);
const errors=await ask("SELECT start, more->>'what' AS what FROM event WHERE kind = 'error' ORDER BY id"),starts=await ask("SELECT id FROM event WHERE kind = 'start' ORDER BY id");
assert.equal(starts.length,2);assert(errors.some(one=>one.what==='RangeError'&&one.start===starts[0].id),JSON.stringify(errors));
// What is left outside the sealed store has no typed word, is taken once, and goes with the desktop that is erased.
await t.run('cosmic zebra-again');
const left=await p.evaluate(()=>{dispatchEvent(new Event('pagehide'));return localStorage.measured;});assert(left.includes('"program"')&&!/zebra/.test(left),left);
assert(!(await ask("SELECT count(*) AS n FROM event WHERE kind = 'program' AND start = (SELECT max(id) FROM event WHERE kind = 'start')"))[0].n);
await p.reload();await t.idle();await p.waitForTimeout(300);
assert.equal((await ask("SELECT count(*) AS n FROM event WHERE kind = 'program' AND name = 'other' AND start = (SELECT id FROM event WHERE kind = 'start' ORDER BY id LIMIT 1 OFFSET 1)"))[0].n,1);
if(process.env.SHOW)console.log(JSON.stringify(await ask(),null,1),JSON.stringify(await ask('SELECT * FROM event'),null,1));
// The tab's own program ends with a batch in hand: that and its end belong to this start.
const ended=await p.evaluate(async()=>{const url=performance.getEntriesByType('resource').find(one=>one.name.endsWith('/measure.js')).name,M=await import(url);
  await M.flush();M.time('ask','held',5);const going=M.flush();M.broken();await going;return JSON.parse(localStorage.measured);});
assert(ended.times.some(one=>one.name==='held')&&ended.events.at(-1).name==='node',JSON.stringify(ended));
await t.type('cosmic erase');await p.waitForFunction(()=>document.querySelector('.term').innerText.includes('Type yes'));await Promise.all([p.waitForNavigation(),t.type('yes')]);await t.idle();
await p.waitForTimeout(300);assert.equal((await ask("SELECT count(*) AS n FROM event WHERE kind = 'start'"))[0].n,1);assert(!(await ask("SELECT count(*) AS n FROM event WHERE kind = 'program' AND start = 0"))[0].n);
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
