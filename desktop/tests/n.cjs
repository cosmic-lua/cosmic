const L=require('./lib.cjs');(async()=>{const d='/tmp/w/d/n1';require('fs').rmSync(d,{recursive:true,force:true});const t=await L.open(d,{viewport:{width:1360,height:820},deviceScaleFactor:1});await t.idle();await t.p.waitForTimeout(700);await t.p.screenshot({path:'n1.png'});await t.run("guide");await t.p.waitForTimeout(300);
const click=async s=>{await t.p.click(`.guide button:has-text(${JSON.stringify(s)})`);await t.idle(30000);await t.p.waitForTimeout(300)};
await click('Draw the sky');await t.p.waitForTimeout(500);await t.p.screenshot({path:'n2.png'});await click('Keep a note');await click('Find the five');await click('Fetch JSON');await click('Run it, and read');console.log((await t.text()).slice(-900));
await click('QR code');await t.p.screenshot({path:'n3.png'});
// two terminals
await t.run('terminal');await t.type('cosmic repl');await t.p.waitForTimeout(700);await t.p.evaluate(()=>{const w=[...document.querySelectorAll('.window')].find(w=>w.querySelector('h2').textContent==='Terminal');w.dispatchEvent(new PointerEvent('pointerdown'))});
const inputs=t.p.locator('.live input');await inputs.first().fill('echo shared > s.txt; cosmic lock');await inputs.first().press('Enter');await t.p.waitForTimeout(900);await inputs.last().fill('local Fs = require("cosmic.fs")');await inputs.last().press('Enter');await inputs.last().fill('Fs.read("s.txt")');await inputs.last().press('Enter');await t.p.waitForTimeout(500);
for(const x of await t.p.locator('.term').allInnerTexts())console.log('=====',x.slice(-300));await t.p.waitForTimeout(100);await t.p.waitForTimeout(300);await t.p.screenshot({path:'n4.png'});
await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)})
