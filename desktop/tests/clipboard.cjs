// The clipboard of the computer as /dev/clipboard, and copy and paste by keys in the windows. Needs `node desktop/serve.mjs`.
const L=require('./lib.cjs'),assert=require('assert');(async()=>{
const t=await L.open(L.dir+'/clipboard',{viewport:{width:1300,height:800},permissions:['clipboard-read','clipboard-write']}),{p}=t;await t.idle();
const has=()=>p.evaluate(()=>navigator.clipboard.readText()),put=x=>p.evaluate(x=>navigator.clipboard.writeText(x),x),until=async want=>{for(let i=0;i<100&&await has()!==want;i++)await p.waitForTimeout(50);assert.equal(await has(),want);};
const asked=()=>p.waitForFunction(()=>document.body.classList.contains('asking')),gone=()=>p.waitForFunction(()=>!document.body.classList.contains('asking'));
const says=async(name,want)=>{await asked();assert.match(await p.locator('#ask .text').innerText(),want);await p.waitForFunction(()=>document.querySelector('#ask .yes').ariaDisabled==='false');await p.click('#ask .'+name);await gone();};
const main=p.locator('.live .entry').first(),twice=async(loc,x=12)=>{const b=await loc.boundingBox();await p.mouse.dblclick(b.x+x,b.y+b.height/2);};
// Written, it is copied, as it is.
await t.run("printf 'heron\\n  übër 🐦\\n' > /dev/clipboard");await until('heron\n  übër 🐦\n');
await t.run("printf '\\377' > /dev/clipboard");await p.waitForFunction(()=>tab.front().node.innerText.includes('it takes text alone'));assert.equal(await has(),'heron\n  übër 🐦\n');
// Read, the person is asked, each time.
for(let i=0;i<2;i++){await t.type('cat /dev/clipboard | wc -l');await says('yes',/^Let a line in a terminal read your clipboard\?$/);await t.idle();assert.match((await t.text()).split('wc -l').at(-1),/\b2\b/);}
await t.type('cat /dev/clipboard');await says('no',/read your clipboard/);await t.idle();assert.match((await t.text()).split('cat /dev/clipboard').at(-1),/did not let a line in a terminal read the clipboard/);
// One that is stopped asks no more.
await t.type('cat /dev/clipboard');await asked();await main.focus();await p.keyboard.press('Control+c');await gone();await t.idle();
// What was written just before is what is read.
await t.type('echo later > /dev/clipboard; cat /dev/clipboard');await says('yes',/read/);await t.idle();assert.match((await t.text()).split('cat /dev/clipboard').at(-1),/later/);
// A program of the person's reads it and writes it.
await p.evaluate(()=>tab.kernel.write('up.tl',new TextEncoder().encode('local Fs = require("cosmic.fs")\nlocal text = Fs.read("/dev/clipboard")!\nlocal out <close> = Fs.open_write("/dev/clipboard")!\nassert(out:write(text:upper()))\n')));await t.type('cosmic up.tl');await says('yes',/read your clipboard/);await t.idle();await until('LATER\n');
// A browser that copies only after a press has the person press.
await p.evaluate(()=>{const {clipboard}=navigator,real=clipboard.writeText.bind(clipboard);let first=true;clipboard.writeText=text=>first?(first=false,Promise.reject(new DOMException('no','NotAllowedError'))):real(text);});
await t.type('echo pressed > /dev/clipboard');await says('yes',/^Let a line in a terminal copy 8 characters to your clipboard\?$/);await until('pressed\n');
// By keys: from the output to the prompt, also where the selection has the focus.
await t.run('echo sparrow');await twice(p.getByText('sparrow',{exact:true}).last());await p.keyboard.press('Control+c');await until('sparrow');await p.keyboard.press('Control+v');assert.equal(await main.inputValue(),'sparrow');
await main.fill('');await twice(p.getByText('sparrow',{exact:true}).last());await p.keyboard.type('hi');assert.equal(await main.inputValue(),'hi');await main.fill('');
// From a file that is shown into the editor, and from there.
await p.evaluate(async()=>{const put=(name,text)=>tab.kernel.write(name,new TextEncoder().encode(text));await put('v.txt','wagtail\n');await put('e.txt','');await tab.desk.view('v.txt');});
const front=p.locator('.window.front');await front.getByText('wagtail').waitFor();await twice(front.getByText('wagtail'));await p.keyboard.press('Control+c');await until('wagtail');
await p.evaluate(()=>tab.edit('e.txt'));const text=p.locator('.editor textarea').last();await text.waitFor();await text.focus();await p.keyboard.press('Control+v');assert.equal(await text.inputValue(),'wagtail');
await p.keyboard.type(' two');await p.keyboard.press('Control+a');await p.keyboard.press('Control+c');await until('wagtail two');
await t.ctx.close();console.log('ok');})().catch(e=>{console.log('FAIL',e);process.exit(1);});
