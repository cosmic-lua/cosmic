// The menu of the desktop, and a desktop whose last window is closed.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/menu';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t,wait=ms=>p.waitForTimeout(ms);await t.idle();
const wrong=[];p.on('pageerror',error=>wrong.push(error.message));
const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),keys=()=>p.evaluate(()=>tab.desk.windows().map(w=>w.key).sort().join(' | '));
const until=async(does,want)=>{let got;for(let i=0;i<60;i++){got=await does();if(got===want)return;await wait(100);}assert.equal(got,want);};
const menu=p.locator('#menu'),rows=()=>menu.locator('button').allInnerTexts(),sky=[1185,700],opens=async()=>{await p.mouse.click(...sky);await menu.waitFor();},press=async text=>{await opens();await menu.getByRole('menuitem',{name:text,exact:true}).click();},closes=()=>p.evaluate(()=>{for(const w of tab.desk.windows())w.shut();});
const OWN=['terminal','chat','agent','files','search','machines','log','guide','pen'];
await opens();assert.deepEqual(await rows(),OWN);
// It lies whole on the screen, takes the arrows, and a press beside it closes it and no more.
{const {x,y,width,height}=await menu.boundingBox();assert(x+width<=1200&&y+height<=760);}await p.keyboard.press('ArrowDown');assert.equal(await p.evaluate(()=>document.activeElement.textContent),'chat');await p.keyboard.press('ArrowUp');await p.keyboard.press('ArrowUp');assert.equal(await p.evaluate(()=>document.activeElement.textContent),'pen');
await p.screenshot({path:L.dir+'/menu.png'});await p.mouse.click(20,740);await wait(300);assert.equal(await menu.isVisible(),false);await opens();await p.keyboard.press('Escape');assert.equal(await menu.isVisible(),false);
await p.mouse.click(...sky,{button:'right'});await menu.waitFor();await p.keyboard.press('Escape');
// What a drag from a window ends in is no press there, nor is one on a window.
{const {x,y}=await p.locator('.window .term').boundingBox();await p.mouse.move(x+30,y+20);await p.mouse.down();await p.mouse.move(...sky,{steps:4});await p.mouse.up();await wait(300);assert.equal(await menu.isVisible(),false);await p.mouse.click(x+200,y+200);await wait(300);assert.equal(await menu.isVisible(),false);}
// The commands of the desktop's own tag come first, then the apps of the person's. An app opens with nothing typed anywhere.
await file('apps/dial.tl','local Ui = require("cosmic.ui")\nUi.run{ title = "Dial", draw = function(): Ui.Node return Ui.text("ticks") end }\n');await file('.config/cosmic/settings','desktop: tag echo from-the-menu; open files\nterminal: tag open dial; open log; echo hi\n');
await opens();assert.deepEqual(await rows(),['echo from-the-menu','open files',...OWN.filter(one=>one!=='files'),'dial']);await p.keyboard.press('Escape');
const said=await t.text();await press('dial');await until(keys,'app apps/dial.tl | terminal 1');await p.locator('.window.apps').getByText('ticks').waitFor();assert.equal(await t.text(),said);
await press('echo from-the-menu');await wait(500);await t.idle();assert.match(await t.text(),/\$ echo from-the-menu\s+from-the-menu/);
// So does one in the row of a window.
await closes();await until(keys,'');await press('terminal');await until(keys,'terminal 1');await t.idle();const before=await t.text();await wait(700);
const row=text=>p.locator('.window .tags').getByRole('button',{name:text,exact:true}).click();await row('open dial');await until(keys,'app apps/dial.tl | terminal 1');await wait(600);await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.terminal)));await row('open log');await until(keys,'app apps/dial.tl | log | terminal 1');assert.equal(await t.text(),before);
await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.terminal)));await row('echo hi');await wait(400);await t.idle();assert.match(await t.text(),/\$ echo hi\s+hi/);
// The last window goes by its ×, and the desktop says how to go on, also after a reload.
await closes();await until(keys,'');const begin=p.locator('#begin');assert(await begin.isVisible());await p.keyboard.type('x');await wait(2600);await p.reload();await begin.waitFor();await wait(1500);assert.equal(await keys(),'');await p.screenshot({path:L.dir+'/menu-bare.png'});
await begin.click();await menu.getByRole('menuitem',{name:'terminal',exact:true}).click();await until(keys,'terminal 1');await t.idle();assert.equal(await begin.isVisible(),false);
// `exit` ends the last one as well, and what was done there is kept.
const id=await p.evaluate(()=>tab.desk.windows()[0].id);await t.run('echo otter');await t.type('exit');await until(keys,'');await until(()=>p.evaluate(id=>tab.desk.closed.has(id),id),true);
await press('terminal');await until(keys,'terminal 1');await t.idle();await t.type(`open ${id}`);await until(keys,'terminal 1 | terminal 2');await p.waitForFunction(id=>/otter/.test(tab.desk.windows().find(w=>w.id===id)?.body.innerText),id);
// So does a line that closes or removes it.
for(const line of ['echo close > /dev/windows/$WINDOWID/ctl','rm -r /dev/windows/$WINDOWID']){await closes();await until(keys,'');await press('terminal');await t.idle();await t.type(line);await until(keys,'');}
// The first command of a bare desktop is entered as it stands in the menu.
await press('echo from-the-menu');await until(keys,'terminal 1');await wait(800);await t.idle();assert.match(await t.text(),/~ \$ echo from-the-menu\s+from-the-menu/);
// A shell that is killed as it does not answer begins again, in the same window.
await closes();await until(keys,'');await press('terminal');await t.idle();await p.evaluate(()=>tab.desk.windows()[0].terminal.shell.break=null);await p.evaluate(()=>tab.desk.windows()[0].terminal.shell.interrupt());await wait(500);await t.idle();assert.equal(await keys(),'terminal 1');assert.match(await t.run('echo again'),/again/);
// The other windows come back without a terminal, and so does the page where it has something to say.
await press('open files');await p.evaluate(()=>tab.desk.windows().find(w=>w.terminal).shut());await wait(2600);await p.reload();await until(()=>keys().catch(()=>''),'files');await wait(1000);assert.equal(await keys(),'files');
// Where a start leaves something out, there is a terminal to mend it with. The page takes three starts within 6 s for failed ones.
await press('dial');await wait(6500);await p.goto(p.url().replace(/[?#].*/,'')+'?plain');await until(()=>keys().catch(()=>''),'files | terminal 1');
assert.deepEqual(wrong,[]);console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
