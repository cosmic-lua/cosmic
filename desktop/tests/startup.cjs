// The person's desktop.tl: it runs from the start, anew when it is saved, hears of its keys and lays out the windows. Needs `node desktop/serve.mjs`.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
fs.rmSync(L.dir+'/startup',{recursive:true,force:true});const t=await L.open(L.dir+'/startup',{viewport:{width:1300,height:800}}),{p}=t;await t.idle();
const until=async(does,want)=>{let got;for(let i=0;i<200;i++){got=JSON.stringify(await does());if(got===JSON.stringify(want))return;await p.waitForTimeout(100);}assert.equal(got,JSON.stringify(want));};
const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
const log=word=>p.evaluate(word=>tab.desk.log().map(one=>one.text).filter(one=>one.includes(word)),word),runs=()=>p.evaluate(()=>[...tab.kernel.live].filter(one=>one.words[0]==='desktop.tl').length);
/** The left edges and the widths of the windows, from the left, in parts of the desktop. */
const stand=()=>p.evaluate(()=>{const {width}=tab.desk.size();return tab.desk.windows().map(({node})=>[node.offsetLeft,node.offsetWidth].map(one=>Math.round(one/width*100))).sort((a,b)=>a[0]-b[0]);});
const front=()=>p.evaluate(()=>tab.desk.windows().find(w=>w.node.classList.contains('front')).key),open=name=>p.evaluate(name=>tab.desk.view(name),name);
// The one of the guide.
const guide=fs.readFileSync(require('path').join(__dirname,'../../doc/guides/desktop-apps.md'),'utf8'),tiles=/```teal file=desktop\.tl\n([^]*?)```/.exec(guide)[1];
await file('a.txt','a\n');await open('a.txt');await file('desktop.tl',tiles);await until(stand,[[0,50],[50,50]]);
await file('b.txt','b\n');await open('b.txt');await until(stand,[[0,33],[33,33],[67,33]]);
await p.setViewportSize({width:1500,height:800});await until(stand,[[0,33],[33,33],[67,33]]);
await p.evaluate(()=>tab.desk.windows().find(w=>w.path==='b.txt').shut());await until(stand,[[0,50],[50,50]]);
assert.deepEqual(await log('placed “'),[],'its moves do not fill the log');
// Its keys go to it alone, also from a field, and all else that is typed goes where it did.
const [left,right]=await p.evaluate(()=>tab.desk.windows().sort((a,b)=>a.node.offsetLeft-b.node.offsetLeft).map(w=>w.key));
const main=p.locator('.live .entry').first();
const [from,there,back]=await front()===left?[left,right,['Control+Alt+ArrowRight','Control+Alt+ArrowLeft']]:[right,left,['Control+Alt+ArrowLeft','Control+Alt+ArrowRight']];
await p.keyboard.press(back[0]);await until(front,there);await p.waitForTimeout(500);await p.keyboard.press(back[1]);await until(front,from);
await main.click();await p.keyboard.type('hl');assert.equal(await main.inputValue(),'hl');await main.fill('');
// It comes with the next start, once, and not with ?plain.
await p.waitForTimeout(2500);await p.reload();await t.idle();await until(runs,1);await open('b.txt');await p.waitForTimeout(6500);await until(stand,[[0,33],[33,33],[67,33]]);
const at=p.url();await p.goto(at+'?plain');await t.idle();await p.waitForTimeout(6500);assert.equal(await runs(),0);await p.goto(at);await t.idle();await until(runs,1);
// Saved, it is the new one alone, which says what it prints and how it ended.
await file('desktop.tl','local Fs = require("cosmic.fs")\nprint("one")\nassert(Fs.stdout:write("half"))\nerror("spoiled")\n');await until(async()=>(await log('desktop.tl: ')).filter(one=>/one$|half|spoiled|status \d/.test(one)).length>=4,true);await until(runs,0);
const write=text=>`local Fs = require("cosmic.fs")\nlocal keys <close> = Fs.open_write("/dev/keys")!\n${text}\nlocal events <close> = Fs.open_read("/dev/events")!\nwhile true do local lines = events:read(100000)! if lines == false then break end for line in lines:gmatch("[^\\n]+") do if line:find('"key"', 1, true) then print("got", line) end end end\n`;
await file('desktop.tl',write('assert(keys:write("ctrl+shift+left\\nf6\\n"))\nlocal ok, why = keys:write("alt+j\\nh\\n")\nprint("asked", ok, why)'));
await until(async()=>(await log('keys')).some(one=>/"h" is a key that types/.test(one)),true);
const told=()=>p.evaluate(()=>tab.desk.events.all.get('key').map(one=>one.key)),before=(await told()).length,since=async()=>(await told()).slice(before);
await p.waitForTimeout(500);await main.click();for(const key of ['F6','Control+Shift+ArrowLeft','Alt+j','F7'])await p.keyboard.press(key);await until(since,['f6','ctrl+shift+left']);await until(async()=>(await log('got')).length,2);
// A version that does not check is told of, and the one before goes on with its keys, until one that does.
const has=await p.evaluate(()=>tab.kernel.bytes('desktop.tl').then(bytes=>new TextDecoder().decode(bytes)));
await file('desktop.tl','local x: integer = "a"\nif x then print("ran") end\n');await until(async()=>(await log('the one before goes on')).length,1);assert((await log('desktop.tl: ')).some(one=>/:1:20: .*not_assignable/.test(one)));assert.equal((await log('desktop.tl: ran')).length,0);assert.equal(await runs(),1);
await p.keyboard.press('F6');await until(since,['f6','ctrl+shift+left','f6']);await until(async()=>(await log('got')).length,3);
// One that only writes a file takes the place of the one before too.
const clock=word=>`local Clock = require("cosmic.clock")\nlocal Fs = require("cosmic.fs")\nfor i = 1, 1000 do\n  Fs.write("now.txt", "${word} " .. tostring(i))!\n  Clock.sleep(Clock.ms(200))!\nend\n`,now=()=>p.evaluate(()=>tab.kernel.bytes('now.txt').then(bytes=>new TextDecoder().decode(bytes??new Uint8Array()).split(' ')[0]));
await file('desktop.tl',clock('old'));await until(now,'old');await file('desktop.tl',clock('new'));await until(now,'new');await until(runs,1);await p.waitForTimeout(1500);assert.equal(await now(),'new');await file('desktop.tl',has);await until(async()=>(await log('asked')).length,2);
// One that a run alone refuses, and one that ends with a function, or requires a file beside it.
await file('desktop.tl','local a = #arg > 5\nlocal b = a and 1 or 2\nprint("ran", b)\n');await until(async()=>(await log('the one before goes on')).length,2);assert.equal((await log('desktop.tl: ran')).length,0);
await file('side.tl','local record Side\nend\nfunction Side.says(): string return "from beside" end\nreturn Side\n');await file('desktop.tl','#!/usr/bin/env cosmic\nlocal Side = require("side")\nreturn function(argv: {string}): integer\n  print("ended", Side.says(), #argv)\n  return 0\nend\n');await until(async()=>(await log('ended\tfrom beside')).length,1);
await file('desktop.tl',has);await until(async()=>(await log('asked')).length,3);await p.waitForTimeout(500);const again=(await since()).length;
// While the page asks something, no key is told, and none of a field for a secret.
await p.evaluate(()=>{self.hand=tab.kernel.hand();hand.reach('example.com',443,true).catch(()=>{});});await p.waitForFunction(()=>document.body.classList.contains('asking'));await p.keyboard.press('F6');await p.evaluate(()=>hand.end());await p.waitForFunction(()=>!document.body.classList.contains('asking'));assert.equal((await since()).length,again);
await t.type('cosmic agent key openrouter');await p.waitForFunction(()=>document.activeElement.type==='password');await p.keyboard.press('F6');await p.keyboard.press('Control+c');await t.idle();assert.equal((await since()).length,again);
// It keeps nothing from being copied or replaced, and goes on after that.
await p.evaluate(()=>tab.whole.idle());const saw=await p.evaluate(()=>tab.whole.still(async()=>[...tab.kernel.live].filter(one=>one.words[0]==='desktop.tl').length));assert.equal(saw,0);await until(runs,1);
// After two starts that did not come up it is left out, and the log says so.
await p.waitForTimeout(6500);await p.evaluate(()=>tab.whole.secret('trying','2'));await p.reload();await t.idle();await until(async()=>(await log('desktop.tl does not run: the last starts')).length,1);assert.equal(await runs(),0);await p.waitForTimeout(6500);await p.reload();await t.idle();await until(runs,1);const count=(await told()).length;
// Without the file nothing runs, and the keys are free again.
await p.evaluate(()=>tab.kernel.remove('desktop.tl'));await until(runs,0);await p.keyboard.press('F6');await p.waitForTimeout(200);assert.equal((await told()).length,count);
// From the shell they are held as long as the file is open.
await t.run('echo alt+j > /dev/keys');await p.keyboard.press('Alt+j');await p.waitForTimeout(200);assert.equal((await told()).length,count);
assert.match(await t.run('echo alt+nothing > /dev/keys'),/is no key/);assert.match(await t.run('cat /dev/keys'),/only written/);
// A task goes on while another reads the events.
await file('desktop.tl','local Clock = require("cosmic.clock")\nlocal Fs = require("cosmic.fs")\nlocal Poll = require("cosmic.poll")\nPoll.run(function()\n  Poll.spawn(function() for i = 1, 3 do print("tick", i) Clock.sleep(Clock.ms(100))! end end)\n  local events <close> = Fs.open_read("/dev/events")!\n  while events:read(1000)! ~= false do end\nend)\n');await until(async()=>(await log('tick')).length,3);
await t.ctx.close();console.log('ok');})().catch(e=>{console.log('FAIL',e);process.exit(1);});
