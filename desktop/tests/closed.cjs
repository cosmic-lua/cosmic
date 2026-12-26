// Windows that were closed: what held something of its own stays in /dev/windows, and comes back.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/closed';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();
const open=()=>p.evaluate(()=>tab.desk.windows().map(w=>[w.id,w.key])),id=async key=>(await open()).find(one=>one[1]===key)?.[0],closes=key=>p.evaluate(key=>tab.desk.windows().find(w=>w.key===key).shut(),key);
const run=async line=>{await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.main)));await p.locator('.window.first .live .entry').focus();const was=(await t.text()).length;await t.type(line);await wait(150);await t.idle();return (await t.text()).slice(was).replace(/^.*\n/,'').replace(/\s*~ \$ $/,'');},wait=ms=>p.waitForTimeout(ms);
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
await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),two);await p.locator('.window.front .live .entry').fill('echo otter-$((40+2))');await p.keyboard.press('Enter');await wait(1200);
await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).shut(),two);await wait(800);await p.reload();await t.idle();await wait(500);
assert.equal((await run('grep -l otter-42 /dev/windows/*/body')).match(/[a-z]\w{3}(?=\/body)/g).includes(two),true);
await run(`open ${two}`);await wait(1200);assert((await open()).some(one=>one[0]===two));assert.match(await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).body.innerText,two),/otter-42/);
await run(`open ${text}`);await wait(1200);assert.equal(await id('edit a.txt'),text);assert.match(await p.locator('textarea[data-path="a.txt"]').inputValue(),/heron waits, sk-or/);assert.equal(await p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('a.txt'))),'saved');
assert.equal(await p.evaluate(()=>tab.desk.closed.size),0);
// Closed and loaded again at once, no text is lost, also where it opens and closes in a row.
const holds=()=>p.locator('textarea[data-path="a.txt"]');await holds().fill('an osprey');await closes('edit a.txt');await p.reload();await t.idle();await wait(1200);
if(!await id('edit a.txt'))await run(`open ${text}`);await holds().waitFor();await wait(500);assert.equal(await holds().inputValue(),'an osprey');assert.equal(await id('edit a.txt'),text);
for(let i=0;i<3;i++){await closes('edit a.txt');await p.evaluate(id=>tab.desk.reopened(id),text);}await closes('edit a.txt');await wait(700);assert.match(await run(`cat /dev/windows/${text}/body`),/an osprey/);await run(`open ${text}`);await holds().waitFor();await wait(500);
// A file that another program wrote opens no site, and takes no other window's id.
await p.evaluate(id=>tab.kernel.write('.local/share/windows/bcdf/closed.json',new TextEncoder().encode(JSON.stringify({id,kind:'terminal',key:'terminal 9',title:'x',closed:'',at:['1px','1px','1px','1px'],past:[],text:[],page:{url:'http://a.example/'}}))),two);await wait(2600);await p.reload();await t.idle();await wait(1200);
await p.evaluate(()=>tab.desk.reopened('bcdf'));await wait(900);{const all=await open();assert(all.some(([id,key])=>id==='bcdf'&&/^terminal/.test(key))&&!all.some(([,key])=>/^site/.test(key)),JSON.stringify(all));}await p.evaluate(()=>tab.desk.windows().find(w=>w.id==='bcdf').shut());await wait(400);
// Removed, it is gone for good, whether it was open or closed; the first terminal stays.
await closes('edit a.txt');await wait(400);await run(`rm -r /dev/windows/${text}`);await wait(400);await run(`rm -r /dev/windows/${two}`);await wait(400);
assert.equal(await p.evaluate(()=>tab.desk.closed.size),0);assert(!(await open()).some(one=>one[0]===two));const main=await id('terminal 1');assert.deepEqual((await run('echo at: $(ls /dev/windows)')).match(/at: (.*)/)[1].split(' ').sort(),(await open()).map(one=>one[0]).sort());
assert.match(await run(`rm -r /dev/windows/${main}`),/the first terminal stays/);assert((await run('ls /dev/windows')).includes(main));
assert.equal(await p.evaluate(async()=>(await tab.cosmic('files')).files.filter(one=>/share\/windows/.test(one.path)).length),0);
// Words of a chat that has no session yet, as with no key, and those that its agent has not heard, stay with it.
await run('open chat');await p.waitForSelector('.say textarea');const talk=await id('chat');
await p.evaluate(id=>{const {chat}=tab.desk.windows().find(w=>w.id===id);chat.sent.push({text:'not heard',own:true,node:document.createElement('div')},{text:'a button of the agent',answers:true,node:document.createElement('div')});chat.text.value='not sent';},talk);
await closes('chat');await wait(500);assert.equal(await p.evaluate(id=>tab.desk.closed.has(id),talk),true);await run(`open ${talk}`);await p.waitForFunction(id=>tab.desk.windows().find(w=>w.id===id)?.chat?.text.value==='not heard\nnot sent',talk);
// Two that are heard as one text are both heard.
assert.deepEqual(await p.evaluate(id=>{const {chat}=tab.desk.windows().find(w=>w.id===id);chat.sent.push({text:'one',own:true},{text:'two',own:true},{text:'one more',own:true});chat.message({type:'message',message:{role:'user',content:'one\n\ntwo'}});return chat.sent.splice(0).map(one=>one.text);},talk),['one more']);
// One in which the person is asked something stays, and is still kept as it closes later.
await p.evaluate(id=>{const w=tab.desk.windows().find(w=>w.id===id),ask=document.getElementById('ask');self.back=[ask.parentNode,ask.nextSibling];w.body.append(ask);},talk);assert.match(await run(`rm -r /dev/windows/${talk}`),/wait for the answer/);
await p.evaluate(()=>back[0].insertBefore(document.getElementById('ask'),back[1]));await closes('chat');await wait(500);assert.equal(await p.evaluate(id=>tab.desk.closed.has(id),talk),true);
await p.evaluate(()=>{const {kernel}=tab,{write}=kernel;self.wrote=[];kernel.write=(path,...rest)=>{wrote.push(path);return write.call(kernel,path,...rest);};});await run(`open ${talk}`);await wait(800);
await run(`rm -r /dev/windows/${talk}`);await wait(400);assert(!(await p.evaluate(()=>wrote)).some(path=>/closed\.json/.test(path)));assert.equal(await p.evaluate(()=>tab.desk.closed.size),0);
// An app's change cannot be kept: it stays at a close, also where its text is empty, and goes as it is removed.
await p.evaluate(()=>tab.kernel.write('apps/note.tl',new TextEncoder().encode(`local Ui = require("cosmic.ui")
local text = "some"
Ui.run{ title = "Note",
  draw = function(): Ui.Node return Ui.editor("note.txt", text, { change = function(now: string) text = now end }) end,
  unsaved = function(): boolean return text ~= "some" end,
}
`)));await wait(500);await run('open note');const app=await p.waitForFunction(()=>tab.desk.windows().find(w=>w.kind()==='app'&&w.body.querySelector('textarea'))?.id).then(x=>x.jsonValue());
await p.locator('.window.apps .editor textarea').last().fill('');await p.waitForFunction(id=>tab.desk.windows().find(w=>w.id===id).unsaved,app);
assert.match(await run(`echo close > /dev/windows/${app}/ctl`),/cannot be kept with it/);assert((await open()).some(one=>one[0]===app));
await run(`rm -r /dev/windows/${app}`);await wait(300);assert(!(await open()).some(one=>one[0]===app));assert.equal(await p.evaluate(()=>tab.desk.closed.size),0);
assert.equal(await p.evaluate(async()=>(await tab.cosmic('files')).files.filter(one=>/share\/windows/.test(one.path)).length),0);
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
