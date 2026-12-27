// The text that a program puts in the bar of the desktop and in that of each window: a clock.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const t=await L.open(L.dir+'/bar',{viewport:{width:1200,height:760}}),{p}=t,wait=ms=>p.waitForTimeout(ms);await t.idle();
const until=async(does,want)=>{let got;for(let i=0;i<100;i++){got=await does();if(want instanceof RegExp?want.test(got):got===want)return got;await wait(100);}assert.fail(`${got} is not ${want}`);};
const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),out=async line=>(await t.run(line)).split('\n').slice(1).join("\n").replace(/~ \$ ?$/,"").trim();
const top=async()=>(await p.locator('#bar span').allInnerTexts()).join(' | '),of=key=>p.evaluate(key=>tab.desk.windows().find(w=>w.key===key)?.node.querySelector('header > .bar').textContent,key),high=()=>p.evaluate(()=>tab.desk.size().height);
const main='terminal 1',tall=await high();
// A line of a shell puts a text there, the last line stands, and an empty one, or none, takes it out. The windows make room for the desktop's bar while it is there.
await t.run('echo hello > /dev/bar');await until(top,'hello');assert.equal(await high(),tall-26);await t.run("printf 'one\\ntwo\\n' > /dev/bar");await until(top,'two');assert.equal(await out('cat /dev/bar'),'two');
await t.run('echo built > /dev/windows/$WINDOWID/bar');await until(()=>of(main),'built');assert.equal(await out('cat /dev/windows/$WINDOWID/bar'),'built');await p.screenshot({path:L.dir+'/bar.png'});
assert.match(await out('cat <> /dev/bar'),/not both/);
await t.run(': > /dev/bar');await until(top,'');assert.equal(await high(),tall);await t.run('echo > /dev/windows/$WINDOWID/bar');await until(()=>of(main),'');assert.equal(await out('cat /dev/windows/$WINDOWID/bar'),'');
// A window as high as the desktop stays whole when the bar comes.
await t.run('echo place 0 0 100% 100% > /dev/windows/$WINDOWID/ctl; echo high > /dev/bar');await until(top,'high');assert.equal(await p.evaluate(()=>tab.desk.windows()[0].node.offsetHeight),tall-26);await t.run('echo place 10% 10% 60% 70% > /dev/windows/$WINDOWID/ctl; : > /dev/bar');
// A program that holds the file open goes on in the same place.
await t.run('for i in 1 2 3; do echo $i; sleep 0.3; done > /dev/bar');await until(top,'3');
// The clock of the guide, in desktop.tl, stands beside the text of the terminal, and goes with its program.
const guide=fs.readFileSync(require('path').join(__dirname,'../../doc/guides/desktop-apps.md'),'utf8'),[,clock]=/```teal file=clock\.tl\n([^]*?)```/.exec(guide);
await file('desktop.tl',clock);await until(top,/^3 \| \w{3} \d\d:\d\d$/);await file('desktop.tl','print("no clock")\n');await until(top,'3');
// An app writes in its own window by WINDOWID, and in the desktop's bar until its window closes.
await file('apps/dial.tl',`local Env = require("cosmic.env")\nlocal Fs = require("cosmic.fs")\nlocal Ui = require("cosmic.ui")\nlocal count: integer = 0\nlocal function tells() Fs.write_output("/dev/windows/" .. (Env.get("WINDOWID") or "") .. "/bar", "turn " .. tostring(count))! Fs.write_output("/dev/bar", "dial " .. tostring(count))! end\ntells()\nUi.run{ title = "Dial", every = 1, tick = function() count = count + 1 tells() end, draw = function(): Ui.Node return Ui.text("ticks") end }\n`);
await p.evaluate(()=>tab.desk.view('apps/dial.tl'));await until(()=>of('app apps/dial.tl'),/^turn [2-9]$/);await until(top,/^3 \| dial [2-9]$/);assert.equal(await of(main),'');await p.screenshot({path:L.dir+'/bar-app.png'});
await p.evaluate(()=>tab.desk.windows().find(w=>w.key==='app apps/dial.tl').shut());await until(top,'3');
// A long text gives way to the title and the buttons.
await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.terminal)));await t.run(`printf '%0400d' 0 | tee /dev/bar > /dev/windows/$WINDOWID/bar`);await until(()=>of(main),/^0{400}$/);
{const [bar,title,close]=await Promise.all(['.bar','h2','.close'].map(one=>p.locator('.window.first > header > '+one).boundingBox()));assert(title.width>30&&bar.x>=title.x+title.width&&bar.x+bar.width<=close.x);assert((await p.locator('#bar').boundingBox()).width<=1200);assert(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));}
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
