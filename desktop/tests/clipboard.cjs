// The clipboard of the computer as /dev/clipboard, and copy and paste by keys in the windows. Needs `node desktop/serve.mjs`.
const L=require('./lib.cjs'),assert=require('assert');(async()=>{
const t=await L.open(L.dir+'/clipboard',{viewport:{width:1300,height:800},permissions:['clipboard-read','clipboard-write']}),{p}=t;await t.idle();
const has=()=>p.evaluate(()=>navigator.clipboard.readText()),put=x=>p.evaluate(x=>navigator.clipboard.writeText(x),x),until=async want=>{for(let i=0;i<100&&await has()!==want;i++)await p.waitForTimeout(50);assert.equal(await has(),want);};
const asked=()=>p.waitForFunction(()=>document.body.classList.contains('asking')),gone=()=>p.waitForFunction(()=>!document.body.classList.contains('asking'));
const says=async(name,want)=>{await asked();assert.match(await p.locator('#ask .text').innerText(),want);await p.waitForFunction(()=>document.querySelector('#ask .yes').ariaDisabled==='false');await p.click('#ask .'+name);await gone();};
const main=p.locator('.live .entry').first(),twice=async(loc,x=12)=>{const b=await loc.boundingBox();await p.mouse.dblclick(b.x+x,b.y+b.height/2);};
// Written, it is copied, as it is.
await t.run("printf 'heron\\n  übër 🐦\\n' > /dev/clipboard");await until('heron\n  übër 🐦\n');
await t.run("printf '\\377' > /dev/clipboard");await p.waitForFunction(()=>tab.front().node.innerText.includes('takes text alone'));assert.equal(await has(),'heron\n  übër 🐦\n');
// A line of the person's reads it unasked, and so does what the line starts. What was written just before is what is read.
const quiet=()=>p.evaluate(()=>{self.asks=0;new MutationObserver(()=>{if(document.body.classList.contains('asking'))asks++;}).observe(document.body,{attributes:true,attributeFilter:['class']});}),unasked=async()=>assert.equal(await p.evaluate(()=>asks),0);await quiet();
assert.match((await t.run('cat /dev/clipboard | wc -l')).split('wc -l').at(-1),/\b2\b/);assert.match((await t.run('echo later > /dev/clipboard; cat /dev/clipboard')).split('cat /dev/clipboard').at(-1),/later/);
const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
await file('up.tl','local Fs = require("cosmic.fs")\nlocal text = Fs.read("/dev/clipboard")!\nlocal out <close> = Fs.open_write("/dev/clipboard")!\nassert(out:write(text:upper()))\n');await t.run('cosmic up.tl');await until('LATER\n');await unasked();
// Where the browser wants a press first, the person is asked for that. One that is stopped asks no more.
await p.evaluate(()=>{const {clipboard}=navigator,real=clipboard.readText.bind(clipboard);clipboard.readText=()=>self.presses?(self.presses=false,real()):Promise.reject(new DOMException('no','NotAllowedError'));document.querySelector('#ask .yes').addEventListener('click',()=>{self.presses=true;},true);self.reads=()=>{clipboard.readText=real;};});
await t.type('cat /dev/clipboard');await says('yes',/^Let a line in a terminal read your clipboard\?$/);await t.idle();assert.match((await t.text()).split('cat /dev/clipboard').at(-1),/LATER/);
await t.type('cat /dev/clipboard');await says('no',/read your clipboard/);await t.idle();assert.match((await t.text()).split('cat /dev/clipboard').at(-1),/did not let a line in a terminal read the clipboard/);
await t.type('cat /dev/clipboard');await asked();await main.focus();await p.keyboard.press('Control+c');await gone();await t.idle();await p.evaluate(()=>reads());
// The person's desktop.tl asks once, also when it starts again, and once more after the yes is taken back.
const log=()=>p.evaluate(()=>tab.desk.log().filter(one=>one.text.includes('has LATER')).length),logs=async want=>{for(let i=0;i<100&&await log()!==want;i++)await p.waitForTimeout(100);assert.equal(await log(),want);},own='print("has " .. require("cosmic.fs").read("/dev/clipboard")!)\n';
await file('desktop.tl',own);await says('yes',/^Let desktop\.tl read your clipboard\?$/);await logs(1);await quiet();await file('desktop.tl',own+'\n');await logs(2);await unasked();
await p.evaluate(()=>tab.kernel.drawn('lib.tl',new TextEncoder().encode('return {}\n')));await file('desktop.tl',own+'\n--\n');await says('yes',/desktop\.tl/);await logs(3);
await t.run('cosmic desktop hosts forget');await file('desktop.tl',own+'\n\n');await says('no',/desktop\.tl/);await p.evaluate(()=>tab.kernel.remove('desktop.tl'));
// An app asks by its file: one that calls itself as another has no yes of that one's.
const app=(name,title)=>p.evaluate(([name,title])=>{const hand=Object.assign(tab.kernel.hand(),{page:{file:`apps/${name}.tl`},from:`the app ${title}`});return import(new URL('clipboard.js',[...document.scripts].find(one=>/app\.js/.test(one.src)).src).href).then(({pastes})=>{self.got=null;pastes(hand,one=>{if(one.bytes)self.got=new TextDecoder().decode(one.bytes);if(one.why)self.got=one.why;},()=>{});});},[name,title]),got=want=>p.waitForFunction(want=>self.got?.includes(want),want);
await app('one','“Notes”');await says('yes',/the app “Notes”/);await got('LATER');await app('one','“Notes”');await got('LATER');await app('two','“Notes”');await says('no',/the app “Notes”/);await got('did not let');
// For an agent auto mode answers, and the person where it is off or not sure, for that once.
const agent=answer=>p.evaluate(async answer=>{const hand=self.last_hand=answer==='again'?last_hand:tab.kernel.hand();if(answer&&answer!=='again'){hand.weighed=async does=>{self.does=does;return {answer,why:'WHY'};};}const {pastes}=await import(new URL('clipboard.js',[...document.scripts].find(one=>/app\.js/.test(one.src)).src).href);self.got=null;pastes(hand,one=>{if(one.bytes)self.got=new TextDecoder().decode(one.bytes);if(one.why)self.got=one.why;},()=>{});},answer);
await quiet();await agent('yes');await got('LATER');assert.match(await p.evaluate(()=>does),/^read the clipboard/);await agent('no');await got('auto mode refused to let the agent read the clipboard: WHY');await unasked();
await agent('ask');await asked();assert.match(await p.locator('#ask .why').innerText(),/Auto mode is not sure: “WHY”/);await says('yes',/^Let the agent read your clipboard\?$/);await got('LATER');await agent();await says('no',/the agent read/);await got('did not let the agent');
// A no of the person's stands against auto mode until they write again.
await p.evaluate(()=>{last_hand.weighed=async()=>({answer:'yes',why:''});});await quiet();await agent('again');await got('did not let the agent');await p.evaluate(()=>last_hand.forgive());await agent('again');await got('LATER');await unasked();
// A browser that copies only after a press has the person press.
await p.evaluate(()=>{const {clipboard}=navigator,real=clipboard.writeText.bind(clipboard);clipboard.writeText=text=>self.pressed?(self.pressed=false,real(text)):Promise.reject(new DOMException('no','NotAllowedError'));document.querySelector('#ask .yes').addEventListener('click',()=>{self.pressed=true;},true);self.again=()=>{clipboard.writeText=real;};});
await t.type('echo pressed > /dev/clipboard');await says('yes',/^Let a line in a terminal copy 8 characters to your clipboard\?$/);await until('pressed\n');
await t.type('for i in 1 2 3; do echo $i$i > /dev/clipboard; done; echo 4 > /dev/clipboard');await t.idle();await says('yes',/copy 2 characters/);await until('4\n');await p.waitForTimeout(500);assert(!await p.evaluate(()=>document.body.classList.contains('asking')),'the newest copy alone asks');
await t.type('echo five > /dev/clipboard');await says('no',/copy 5/);await p.waitForFunction(()=>tab.front().node.innerText.includes('did not let a line in a terminal write to the clipboard'));await p.evaluate(()=>again());
// What was stopped is not copied.
await file('half.tl','local Fs = require("cosmic.fs")\nlocal out <close> = Fs.open_write("/dev/clipboard")!\nassert(out:write("half"))\nwhile true do end\n');await t.type('cosmic half.tl');await p.waitForTimeout(700);await p.keyboard.press('Control+c');await t.idle();await p.waitForTimeout(300);assert.equal(await has(),'4\n');
// By keys: from the output to the prompt, also where the selection has the focus.
await t.run('echo sparrow');await twice(p.getByText('sparrow',{exact:true}).last());await p.keyboard.press('Control+c');await until('sparrow');await p.keyboard.press('Control+v');assert.equal(await main.inputValue(),'sparrow');
await main.fill('');await twice(p.getByText('sparrow',{exact:true}).last());await p.keyboard.type('hi');assert.equal(await main.inputValue(),'hi');await main.fill('');
// The pen has its own keys.
await twice(p.getByText('sparrow',{exact:true}).last());await p.evaluate(()=>document.querySelector('.window.front .pencil').click());await p.waitForFunction(()=>document.body.classList.contains('pen'));await p.keyboard.type('x');assert.equal(await main.inputValue(),'');await p.keyboard.press('Escape');await p.waitForFunction(()=>!document.body.classList.contains('pen'));
// From a file that is shown into the editor, and from there.
await p.evaluate(async()=>{const put=(name,text)=>tab.kernel.write(name,new TextEncoder().encode(text));await put('v.txt','wagtail\n');await put('e.txt','');await tab.desk.view('v.txt');});
const front=p.locator('.window.front');await front.getByText('wagtail').waitFor();await twice(front.getByText('wagtail'));await p.keyboard.press('Control+c');await until('wagtail');
await p.evaluate(()=>tab.edit('e.txt'));const text=p.locator('.editor textarea').last();await text.waitFor();await text.focus();await p.keyboard.press('Control+v');assert.equal(await text.inputValue(),'wagtail');
await p.keyboard.type(' two');await p.keyboard.press('Control+a');await p.keyboard.press('Control+c');await until('wagtail two');
await t.ctx.close();console.log('ok');})().catch(e=>{console.log('FAIL',e);process.exit(1);});
