// Cmd-A, or Ctrl-A, selects the text of the window in front, and nothing of another. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');(async()=>{const t=await start(require('./lib.cjs').dir+'/all',{permissions:['clipboard-read','clipboard-write']}),{p}=t;
const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),chosen=()=>p.evaluate(()=>getSelection().toString().trim());
const all=async()=>{await p.keyboard.press('ControlOrMeta+a');await p.waitForTimeout(150);return chosen();},view=async name=>{await p.evaluate(name=>tab.desk.view(name),name);await p.waitForFunction(name=>tab.desk.windows().find(w=>w.node.matches('.front'))?.path===name&&/heron|hawk/.test(document.querySelector('.window.front .body').textContent),name);};
await file('one.md','# One\n\nA heron.\n');await file('two.txt','a hawk\nand more\n');await view('one.md');await view('two.txt');await p.evaluate(()=>document.activeElement.blur());
assert.equal(await all(),'a hawk\nand more');await view('one.md');assert.equal(await all(),'One\nA heron.');
// A terminal: the line at the prompt first, then what stands above it, also what is out of sight, and it can be copied.
await t.type('seq 1 3000');await t.idle();await p.locator('.window.front .entry').fill('echo hi');await p.keyboard.press('ControlOrMeta+a');
assert.deepEqual(await p.evaluate(()=>{const {selectionStart:a,selectionEnd:b}=document.activeElement;return[a,b];}),[0,7]);let got=await all();assert.match(got,/\n1\n2\n[^]*\n2999\n3000/);assert(!/echo hi|heron|hawk/.test(got),got.slice(-200));
await p.keyboard.press('ControlOrMeta+c');await p.waitForTimeout(300);got=await p.evaluate(()=>navigator.clipboard.readText());assert.match(got,/\n1\n2\n[^]*\n2999\n3000/);assert(!/heron|hawk/.test(got));
await p.locator('.window.front .entry').fill('');await p.locator('.window.front .entry').focus();assert.match(await all(),/3000$/);
// The prompt still has the keys: what is typed goes there.
await p.keyboard.type('x');await p.waitForFunction(()=>document.querySelector('.window.front .entry').value==='x');await p.keyboard.press('Backspace');
// Where nothing stands above the prompt, it keeps the keys too; and a program ends at the second Ctrl-C, as the first one copies.
await p.keyboard.type('sleep 60');await p.keyboard.press('Enter');await p.waitForTimeout(600);await all();await p.keyboard.press('Control+c');await p.keyboard.press('Control+c');await t.idle();
await p.keyboard.type('clear');await p.keyboard.press('Enter');await p.waitForTimeout(500);await all();await p.keyboard.type('y');await p.waitForFunction(()=>document.querySelector('.window.front .entry').value==='y');await p.keyboard.press('Backspace');
// A keyboard with other letters, and a box to tick, which has no text of its own.
await view('one.md');await p.evaluate(()=>{getSelection().removeAllRanges();const box=Object.assign(document.createElement('input'),{type:'checkbox',id:'tick'});document.querySelector('.window.front .page').append(box);box.focus();});assert.equal(await all(),'One\nA heron.');
await p.evaluate(()=>{document.querySelector('#tick').remove();getSelection().removeAllRanges();const how=/Mac/.test(navigator.platform)?{metaKey:true}:{ctrlKey:true};document.body.dispatchEvent(new KeyboardEvent('keydown',{key:'ф',code:'KeyA',bubbles:true,cancelable:true,...how}));});assert.equal(await chosen(),'One\nA heron.');
// An editor, also with the focus elsewhere, and a chat.
await t.type('edit two.txt');await p.waitForSelector('.window.front .editor textarea');await p.waitForTimeout(500);await p.evaluate(()=>document.activeElement.blur());await all();
assert.equal(await p.evaluate(()=>{const field=document.activeElement;return field.value.slice(field.selectionStart,field.selectionEnd);}),'a hawk\nand more\n');
await t.type('open chat');await p.waitForSelector('.front .message textarea');t.play.reply='The sky is blue.';await p.fill('.front .message textarea','what is there');await p.keyboard.press('Enter');await p.waitForFunction(()=>/sky is blue/.test(document.querySelector('.front .told').innerText)&&document.querySelector('.front > header > .stop').hidden,null,{timeout:20000});await p.waitForTimeout(400);
await p.locator('.front .message textarea').focus();got=await all();assert.match(got,/what is there[^]*The sky is blue\.$/);assert(!/heron|hawk|Send/.test(got),got);
console.log('all ok');await t.ctx.close();})().catch(error=>{console.log('FAIL',error);process.exit(1);});
