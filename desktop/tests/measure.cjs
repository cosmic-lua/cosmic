// What the desktop measures of itself: that it is there, in SQL, and that nothing of the person's is in it.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/measure';fs.rmSync(d,{recursive:true,force:true});let t=await L.open(d),{p}=t;await t.idle();
const ask=sql=>p.evaluate(async sql=>{const agent=tab.kernel.hand();try{return (await agent.act('measure',{sql})).rows;}finally{agent.end();}},sql);
// A file, a line and a program with words that are to stay out.
await t.run('echo zebra-secret > zebra.txt; cosmic --version; cosmic zebra-verb');
await t.run('open zebra.txt');await p.waitForFunction(()=>document.querySelectorAll('.window').length>1);
await p.locator('.live .entry').first().focus();await t.type('open files');await p.waitForFunction(()=>[...document.querySelectorAll('.app')].some(app=>app.innerText.includes('zebra.txt')));
await p.evaluate(()=>{setTimeout(()=>{const end=performance.now()+120;while(performance.now()<end);throw new TypeError('zebra went wrong');},0);});await p.waitForTimeout(500);
const [start]=await ask("SELECT ms, more->>'node' AS node, more->>'first' AS first FROM event WHERE kind = 'start'");
assert(start.ms>start.node&&start.node>0,JSON.stringify(start));
const ran=await ask("SELECT name, ms, more->>'status' AS status, more->>'memory' AS memory, more->>'started' AS started FROM event WHERE kind = 'program' ORDER BY id");
assert(ran.some(one=>one.name==='--version'||one.name==='other'&&one.status===0),JSON.stringify(ran));assert(ran.every(one=>one.started<=one.ms&&(one.status===130||one.memory>1e6)),JSON.stringify(ran));
assert(ran.some(one=>one.name==='other'&&one.status!==0),JSON.stringify(ran));
assert.equal((await ask("SELECT count(*) AS n FROM event WHERE kind = 'frame' AND ms > 100"))[0].n>0,true);
const kinds=(await ask('SELECT DISTINCT kind FROM summary')).map(one=>one.kind);
for(const kind of ['start','ask','node','program','app','draw','frame','call'])assert(kinds.includes(kind),`${kind}: ${kinds}`);
// An app of the person's has its own name, with nothing in it for that. One of its views is slow.
const app=await p.evaluate(async()=>{const agent=tab.kernel.hand();try{
  await tab.kernel.drawn('apps/mine.tl',new TextEncoder().encode(`local Clock = require("cosmic.clock")\nlocal Measure = require("cosmic.measure")\nlocal Sqlite = require("cosmic.sqlite")\nlocal Ui = require("cosmic.ui")\nlocal n = 0\nUi.run({ title = "Mine", draw = function(): Ui.Node\n  do\n    local _ <close> = Measure.span("think")\n    local db <close> = Sqlite.memory()!\n    db:exec("SELECT 1")!\n    db:one("SELECT 'zebra'")!\n  end\n  Measure.event("drawn", { n = n })\n  if n == 1 then Clock.sleep(Clock.ms(120))! end\n  return Ui.button("Go " .. tostring(n), function() n = n + 1 end)\nend })\n`));
  return await agent.act('open',{what:'mine'});}finally{agent.end();}});
assert.deepEqual(app.problems,[]);assert(app.ms>0,JSON.stringify(app));
await p.locator('.apps button',{hasText:'Go 0'}).click();await p.locator('.apps button',{hasText:'Go 1'}).waitFor();
const mine=Object.fromEntries((await ask("SELECT kind, count, most FROM summary WHERE name = 'apps/mine.tl'")).map(one=>[one.kind,one]));
assert(mine.app.count===1&&mine.view.count===1&&mine.view.most>=120&&mine.draw.count===2,JSON.stringify(mine));
assert.equal((await ask("SELECT ms FROM event WHERE kind = 'view' AND name = 'apps/mine.tl' AND ms > 100")).length,1);
// What it told of itself, and the library for it.
await p.waitForTimeout(1500);await p.locator('.apps button',{hasText:'Go 1'}).click();await p.locator('.apps button',{hasText:'Go 2'}).waitFor();await p.waitForTimeout(1500);
const told=await ask("SELECT kind, name, count FROM summary WHERE name LIKE 'apps/mine.tl%' AND kind IN ('span', 'sql')");
assert(told.some(one=>one.kind==='span'&&one.name==='apps/mine.tl think'&&one.count>=2)&&told.some(one=>one.kind==='sql'&&one.name==='apps/mine.tl'&&one.count>=2),JSON.stringify(told));
assert((await ask("SELECT more->>'n' AS n FROM event WHERE kind = 'event' AND name = 'apps/mine.tl drawn' ORDER BY id")).length>=2);
// What an app says of itself has limits: none of this harms the rest, or poses as the desktop's own.
await p.evaluate(async()=>{const url=performance.getEntriesByType('resource').find(one=>one.name.endsWith('/measure.js')).name,M=await import(url),one=(more)=>({kind:'span',name:'bad',under:1,count:1,failed:0,total:1,most:1,...more});
  const said=(called,times,events=[])=>M.from(called,[...times.map(time=>({time})),...events.map(event=>({event}))].map(JSON.stringify).join('\n')+'\n'+'x'.repeat(500000));
  said('./apps/evil.tl',[one({count:9e18}),one({failed:2}),one({total:-1}),one({kind:'ask',name:'read',count:99}),one({name:'good'}),one({name:'null',most:null})],Array.from({length:2000},(_,i)=>({at:i*60000,kind:'span',name:'e'+i,ms:1,more:{'a key':1,ok:'x'.repeat(100)}})));
  said('apps/two.tl',[null,one({name:{toString:1}}),...Array.from({length:600},(_,i)=>one({name:'n'+i})),one({kind:'sql',name:'SELECT 1'})]);
  M.event('error','after');});
assert.deepEqual(await ask("SELECT name, count FROM summary WHERE kind = 'sql' AND name = 'apps/two.tl'"),[{name:'apps/two.tl',count:1}]);
assert.equal((await ask("SELECT sum(count) AS n FROM summary WHERE kind = 'span' AND (name = 'other' OR name LIKE 'apps/two.tl %')"))[0].n,600);
assert.deepEqual((await ask("SELECT name, count FROM summary WHERE name LIKE '%evil%'")),[{name:'apps/evil.tl good',count:1}]);
assert((await ask("SELECT count(*) AS n FROM event WHERE name LIKE '%evil%'"))[0].n<=30&&(await ask("SELECT count(*) AS n FROM event WHERE name = 'after'"))[0].n===1);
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
// Where the files stay, the terminal says why, though the tab's program ended for it.
await p.evaluate(()=>{const {prototype}=FileSystemDirectoryHandle;self.removes=prototype.removeEntry;prototype.removeEntry=async()=>{throw new Error('in use');};});
await t.type('cosmic desktop erase');await p.waitForFunction(()=>document.querySelector('.term').innerText.includes('[y/n]'));await t.type('yes');await p.waitForFunction(()=>document.querySelector('.term').innerText.includes('were not erased'));await t.idle();
await p.reload();await t.idle();
await t.type('cosmic desktop erase');await p.waitForFunction(()=>document.querySelector('.term').innerText.includes('[y/n]'));await Promise.all([p.waitForNavigation(),t.type('yes')]);await t.idle();
await p.waitForTimeout(300);assert.equal((await ask("SELECT count(*) AS n FROM event WHERE kind = 'start'"))[0].n,1);assert(!(await ask("SELECT count(*) AS n FROM event WHERE kind = 'program' AND start = 0"))[0].n);
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
