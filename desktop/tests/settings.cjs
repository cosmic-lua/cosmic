// The settings of a window as a file: an editor, an app and a chat, over a reload and a close.
const L=require('./lib.cjs'),assert=require('assert'),{start}=require('./agent.cjs');(async()=>{
const t=await start(L.dir+'/settings'),{p}=t,wait=ms=>p.waitForTimeout(ms);
await t.ctx.route(u=>u.hostname==='openrouter.ai'&&u.pathname==='/api/v1/models',r=>r.fulfill({status:200,headers:{'access-control-allow-origin':'*','content-type':'application/json'},body:JSON.stringify({data:['one/big','two/small','three/other'].map(id=>({id}))})}));
const id=key=>p.evaluate(key=>tab.desk.windows().find(w=>w.key===key)?.id,key),run=async line=>{await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.key==="terminal 1")));await p.locator('.window.first .live .entry').focus();const was=(await t.text()).length;await t.type(line);await wait(150);await t.idle();return (await t.text()).slice(was).replace(/^.*\n/,'').replace(/\s*~ \S $/,'');};
await p.evaluate(()=>tab.kernel.write('a.tl',new TextEncoder().encode('local x = 1\n')));await p.evaluate(()=>tab.edit('a.tl'));
const a=await id('edit a.tl'),long=()=>p.evaluate(()=>{const e=document.querySelector('[data-path="a.tl"]').parentNode;return [e.classList.contains('long'),e.classList.contains('numbered')];});
assert.match(await run(`ls /dev/windows/${a}`),/settings/);assert.match(await run(`cat /dev/windows/${a}/settings`),/^wrap on +# on, off\nnumbers on +# on, off\ntag\s*$/);
await run(`echo wrap off > /dev/windows/${a}/settings`);assert.deepEqual(await long(),[true,true]);
// A line that is wrong sets nothing, also none of the others.
assert.match(await run(`printf 'numbers off\\nwrap maybe\\n' > /dev/windows/${a}/settings`),/wrap is one of on, off at line 2/);assert.deepEqual(await long(),[true,true]);
assert.match(await run(`echo wrapp on > /dev/windows/${a}/settings`),/there is wrap, numbers and tag/);
// The editor has the file as any other, and shows what holds once it is saved.
await run(`open /dev/windows/${a}/settings`);const file=p.locator(`textarea[data-path="/dev/windows/${a}/settings"]`);await file.waitFor();assert.match(await file.inputValue(),/^wrap off/);
await file.fill('numbers off');await p.keyboard.press('Control+s');await wait(500);assert.deepEqual(await long(),[true,false]);assert.match(await file.inputValue(),/^wrap off .*\nnumbers off /);
await file.fill('numbers maybe');await p.keyboard.press('Control+s');await wait(500);assert.match(await p.locator('.window',{has:file}).innerText(),/numbers is one of on, off/);await p.evaluate(()=>tab.desk.windows().find(w=>w.key.endsWith('/settings')).shut());await p.evaluate(()=>tab.desk.windows().find(w=>w.key.endsWith('/settings'))?.shut());
assert.match(await run('open /dev/windows/zzzz/settings'),/that window is closed/);
// Every window has the commands under its title, and some have no other.
assert.match(await run('cat /dev/windows/$WINDOWID/settings'),/^tag\s*$/);assert.match(await run('echo wrap on > /dev/windows/$WINDOWID/settings'),/there is tag/);
// It lasts over a reload, and with a text that is closed and not saved.
await wait(3000);await p.reload();await t.idle();await wait(1000);assert.deepEqual(await long(),[true,false]);
await p.locator('textarea[data-path="a.tl"]').fill('local y = 2');await p.evaluate(()=>tab.desk.windows().find(w=>w.key==='edit a.tl').shut());await wait(500);await run(`open ${a}`);await wait(1000);assert.deepEqual(await long(),[true,false]);
// An app says what it has.
await p.evaluate(()=>tab.kernel.write('apps/dial.tl',new TextEncoder().encode(`local Ui = require("cosmic.ui")
local size = 14
Ui.run({ title = "Dial", draw = function(): Ui.Node return Ui.text("size " .. tostring(size)) end,
  settings = function(): {Ui.Setting}
    return { { name = "size", value = tostring(size), least = 10, most = 30, change = function(value: string) size = math.tointeger(tonumber(value)) or 0 end } }
  end })
`)));await run('open dial');await p.getByText('size 14',{exact:true}).waitFor();let dial=await p.evaluate(()=>tab.desk.windows().find(w=>w.app).id);
await run(`echo size 20 > /dev/windows/${dial}/settings`);await p.getByText('size 20',{exact:true}).waitFor();assert.match(await run(`echo size 40 > /dev/windows/${dial}/settings`),/10 to 30/);assert.match(await run(`cat /dev/windows/${dial}/settings`),/^size 20 +# 10 to 30\ntag\s*$/);
// Two writes at once, and one that goes back to what it had before; and an editor of the file follows.
assert.equal(await p.evaluate(async id=>{const {EDIT}={EDIT:'/dev/windows/'+id+'/settings'};await tab.edit(EDIT);return document.querySelector(`[data-path="${EDIT}"]`).value.slice(0,7);},dial),'size 20');
const shows=()=>p.evaluate(id=>document.querySelector(`[data-path="/dev/windows/${id}/settings"]`).value.slice(0,7),dial);
await run(`echo size 25 > /dev/windows/${dial}/settings; echo size 14 > /dev/windows/${dial}/settings`);assert.match(await run(`cat /dev/windows/${dial}/settings`),/^size 14/);await wait(300);assert.equal(await shows(),'size 14');
await p.locator(`textarea[data-path="/dev/windows/${dial}/settings"]`).fill('size 20');await p.keyboard.press('Control+s');await wait(500);assert.equal(await shows(),'size 20');
// What was set of it is there after a reload, also where it is what the app has by itself, and the editor of its settings too; the person's file has what a new window begins with.
await wait(3000);await p.reload();await t.idle();await p.getByText('size 20',{exact:true}).waitFor();await p.locator(`textarea[data-path="/dev/windows/${dial}/settings"]`).waitFor({timeout:15000});await wait(800);assert.equal(await shows(),'size 20');await p.evaluate(()=>tab.desk.windows().find(w=>w.key.endsWith('/settings')).shut());
await run(`echo size 14 > /dev/windows/${dial}/settings`);await p.evaluate(()=>tab.kernel.write('.config/cosmic/settings',new TextEncoder().encode('dial: size 12\n')));await wait(3000);await p.reload();await t.idle();await wait(2500);assert.match(await run(`cat /dev/windows/${dial}/settings`),/^size 14/);
await p.evaluate(()=>tab.kernel.write('.config/cosmic/settings',new TextEncoder().encode('*.tl: wrap off\n*.tl: numbers maybe\neditor: numbers on\ndial: size 12\n# agent: model one/big\n')));
await p.evaluate(()=>tab.desk.windows().find(w=>w.app).shut());await p.evaluate(()=>tab.edit('b.tl'));await wait(500);assert.deepEqual(await p.evaluate(()=>{const e=document.querySelector('[data-path="b.tl"]').parentNode;return [e.classList.contains('long'),e.classList.contains('numbered')];}),[true,true]);
await p.evaluate(()=>tab.edit('c.txt'));await wait(500);assert.deepEqual(await p.evaluate(()=>{const e=document.querySelector('[data-path="c.txt"]').parentNode;return [e.classList.contains('long'),e.classList.contains('numbered')];}),[false,true]);
await run('open dial');await p.getByText('size 12',{exact:true}).waitFor();
// And a chat has its model, as its bar shows it.
await run('open chat');await p.waitForSelector('.message textarea');await wait(1500);const chat=await id('chat');assert.match(await run(`cat /dev/windows/${chat}/settings`),/^model anthropic\/claude-sonnet-5.6 +# .*two\/small/);
await run(`echo model two/small > /dev/windows/${chat}/settings`);assert.equal(await p.locator('header select.model').inputValue(),'two/small');assert.equal(await p.evaluate(()=>tab.desk.windows().find(w=>w.key==='chat').chat.next),'two/small');
await run('cosmic agent model three/other');assert.match(await run('cat .config/cosmic/settings'),/dial: size 12\n# agent: model one\/big\nagent: model three\/other/);
assert.match(await run(`echo model four > /dev/windows/${chat}/settings`),/model is one of/);
// A draft in the file of an app's settings outlives two reloads, behind the terminal that is in use, and an app that stands still holds up no reload.
dial=await p.evaluate(()=>tab.desk.windows().find(w=>w.app).id);await p.evaluate(id=>tab.edit(`/dev/windows/${id}/settings`),dial);await p.locator(`textarea[data-path="/dev/windows/${dial}/settings"]`).fill('size 29');await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.key==="terminal 1")));await wait(3000);
for(const ms of [600,2500]){await p.reload();await t.idle();await wait(ms);}assert.equal(await shows(),'size 29');assert(await p.evaluate(()=>tab.desk.windows().find(w=>w.key==="terminal 1").node.classList.contains('front')));
// What is written to an app that just opened is no default's.
await p.evaluate(()=>tab.desk.windows().find(w=>w.key.endsWith('/settings')).shut());await p.evaluate(()=>tab.desk.windows().find(w=>w.key.endsWith('/settings'))?.shut());await p.evaluate(()=>tab.desk.windows().find(w=>w.app).shut());
await p.evaluate(async()=>{await tab.desk.view('apps/dial.tl');const w=tab.desk.windows().find(w=>w.app);await (await w.settings())[0].change('21');});await wait(800);await p.getByText('size 21',{exact:true}).waitFor();
// The model lasts with no word said.
await wait(3000);await p.reload();await t.idle();await wait(2000);assert.match(await run(`cat /dev/windows/${chat}/settings`),/^model two\/small/);
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
