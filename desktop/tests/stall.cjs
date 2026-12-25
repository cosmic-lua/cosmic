// A network that stops: the start says so, or goes on once the network is back.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/stall1';fs.rmSync(d,{recursive:true,force:true});
const {chromium}=require('playwright');const ctx=await chromium.launchPersistentContext(d,{viewport:{width:1200,height:760}});const p=ctx.pages()[0];
await p.addInitScript(()=>{const was=AbortSignal.timeout;AbortSignal.timeout=ms=>was.call(AbortSignal,ms/20)});
let cut=true;await p.route('**/tabos/index.json',r=>cut?undefined:r.continue());
await p.goto('http://localhost:8090/');await p.waitForTimeout(3300);assert.equal(await p.locator('#who').innerText(),'loading');await p.waitForTimeout(4500);assert.match((await p.locator('#gate').innerText()).replace(/\s+/g,' '),/did not start the network gave no answer in time Load again/);
cut=false;await p.locator('#act').click();await p.waitForFunction(()=>/\$/.test(document.querySelector('.term')?.innerText??''),null,{timeout:20000});console.log('started after');
// Parts that fail at first come later.
await ctx.close();const c2=await chromium.launchPersistentContext(d+'b',{viewport:{width:1200,height:760}}),q=c2.pages()[0];let off=true,held=0;await q.route(/\/cosmic\/\d\d+\.wasm/,r=>off?(held++,r.abort()):r.continue());
await q.goto('http://localhost:8090/');await q.waitForFunction(()=>/\$/.test(document.querySelector('.term')?.innerText??''),null,{timeout:20000});
await q.keyboard.type('ls; cat notes.tl | head -1\n');await q.waitForTimeout(2500);assert.doesNotMatch(await q.locator('.term').innerText(),/\ncosmic: /);assert(held>0);off=false;await q.evaluate(()=>dispatchEvent(new Event('online')));await q.waitForTimeout(3000);await q.keyboard.type('cosmic --version\n');await q.waitForFunction(()=>/cosmic --version\s+cosmic [\w.-]+/.test(document.querySelector('.term').innerText),null,{timeout:15000});await c2.close();fs.rmSync(d+'b',{recursive:true,force:true})})().catch(e=>{console.log(e.message);process.exit(1)})
