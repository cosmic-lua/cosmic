// A network that stops: the start says so, or goes on once the network is back.
const L=require('./lib.cjs'),fs=require('fs');(async()=>{const d='/tmp/w/d/stall1';fs.rmSync(d,{recursive:true,force:true});
const {chromium}=require('playwright');const ctx=await chromium.launchPersistentContext(d,{viewport:{width:1200,height:760}});const p=ctx.pages()[0];
await p.addInitScript(()=>{const was=AbortSignal.timeout;AbortSignal.timeout=ms=>was.call(AbortSignal,ms/20)});
let cut=true;await p.route('**/tabos/index.json',r=>cut?undefined:r.continue());
await p.goto('http://localhost:8090/');await p.waitForTimeout(3300);console.log('at 3 s:',await p.locator('#who').innerText());await p.waitForTimeout(4500);console.log('at 8 s:',(await p.locator('#gate').innerText()).replace(/\s+/g,' '));
cut=false;await p.locator('#act').click();await p.waitForFunction(()=>/\$/.test(document.querySelector('.term')?.innerText??''),null,{timeout:20000});console.log('started after');
// Parts that fail at first come later.
await ctx.close();const c2=await chromium.launchPersistentContext(d+'b',{viewport:{width:1200,height:760}}),q=c2.pages()[0];let off=true,held=0;await q.route(/\/cosmic\/\d\d+\.wasm/,r=>off?(held++,r.abort()):r.continue());
await q.goto('http://localhost:8090/');await q.waitForFunction(()=>/\$/.test(document.querySelector('.term')?.innerText??''),null,{timeout:20000});
await q.keyboard.type('ls; cat notes.tl | head -1\n');await q.waitForTimeout(2500);console.log((await q.locator('.term').innerText()).slice(-160));off=false;await q.evaluate(()=>dispatchEvent(new Event('online')));await q.waitForTimeout(3000);console.log('refused',held);await q.keyboard.type('cosmic --version\n');await q.waitForTimeout(1500);console.log((await q.locator('.term').innerText()).slice(-70));await c2.close();fs.rmSync(d+'b',{recursive:true,force:true})})().catch(e=>{console.log(e.message);process.exit(1)})
