// The microphone of a talk where the computer itself writes down what is said, with a worker and a graphics chip that this test plays:
// voice-chip.cjs has the real ones. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');
const WORKER=`import {KEEP,files} from '/voice.js';
 self.onmessage=async({data:{id,sound}})=>{if(!sound){const all=Object.values(await files());postMessage({part:.5});await new Promise(done=>setTimeout(done,600));const cache=await caches.open(KEEP);for(const {url} of all)await cache.put(url,new Response('x'));return postMessage({id,words:''});}
  if(sound.length>16000*60)return postMessage({id,error:'too long'});await new Promise(done=>setTimeout(done,50));postMessage({id,words:sound.length<16000?'draw':'Draw a clock.'});};
 Object.defineProperty(navigator,'gpu',{value:{requestAdapter:async()=>({info:{},features:new Set()})}});`;
const CHIP={content:`self.chip=true;Object.defineProperty(navigator,'gpu',{configurable:true,value:{requestAdapter:async()=>chip?{info:{},features:new Set()}:{info:{isFallbackAdapter:true},features:new Set()}}});`};
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/voice',{args:['--use-fake-device-for-media-stream','--use-fake-ui-for-media-stream']}),{p,ctx}=t;let asked=0,worker=WORKER;const cors={'access-control-allow-origin':'*','access-control-allow-headers':'*'};
 await ctx.route(/audio\/transcriptions/,r=>{if(r.request().method()==='OPTIONS')return r.fulfill({status:204,headers:cors});asked++;return r.fulfill({status:200,headers:{...cors,'content-type':'application/json'},body:'{"text":"from afar"}'});});
 await ctx.route(/\/voice-worker\.js$/,r=>r.fulfill({contentType:'text/javascript',body:worker}));
 await ctx.addInitScript(CHIP);await p.reload();await t.idle();await t.type('open chat');await p.waitForSelector('.say .ear');await p.waitForTimeout(1000);
 const ear=p.locator('.say .ear'),field=p.locator('.say textarea'),offer=p.locator('.told .hearer, .talk .hearer').first(),rests=()=>p.waitForFunction(()=>{const ear=document.querySelector('.say .ear');return !ear.disabled&&!ear.matches('.on');});
 // A chip that the processor plays is none.
 await p.evaluate(()=>{chip=false});await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(600);await ear.click();await rests();assert.equal(await field.inputValue(),'from afar');assert.equal(await p.locator('.hearer').count(),0);
 // It is offered once beside what is said, which goes the old way until the person has loaded it.
 await p.evaluate(()=>{chip=true});await field.fill('');for(const _ of [1,2]){await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(600);await ear.click();await rests();}
 assert.equal(await field.inputValue(),'from afar from afar');assert.equal(asked,3);assert.equal(await p.locator('.hearer').count(),1);assert.match(await offer.innerText(),/Load 3\d\d MB/);
 await offer.getByRole('button').click();await p.waitForFunction(()=>document.querySelector('.hearer button')?.textContent==='50%');await p.waitForFunction(()=>/From now on/.test(document.querySelector('.hearer').textContent));
 assert.match(await ear.getAttribute('title'),/^Speak: This computer/);
 // The words come while they are said, after what stands there.
 await field.fill('Now:');await ear.click();await p.waitForFunction(()=>document.querySelector('.say textarea').value==='Now: draw');await p.waitForFunction(()=>document.querySelector('.say textarea').value==='Now: Draw a clock.');assert.equal(await p.locator('.ear.on').count(),1);
 await ear.click();await rests();assert.equal(await field.inputValue(),'Now: Draw a clock.');assert.equal(asked,3,'no sound left the page');
 // Send waits for the last words.
 await field.fill('');await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(1500);await p.locator('.say .main').click();await p.waitForFunction(()=>[...document.querySelectorAll('.mine, .told .page > blockquote')].some(node=>node.textContent.trim()==='Draw a clock.'));
 // A page that comes again hears by it at once, and a fault is told.
 worker='throw new Error("broken")';await p.reload();await t.idle();await p.waitForSelector('.say .ear');await p.waitForFunction(()=>/This computer/.test(document.querySelector('.say .ear').title));await field.fill('kept');await ear.click();
 await p.waitForFunction(()=>/This computer did not write it down/.test(document.body.innerText));await rests();assert.equal(await field.inputValue(),'kept');assert.equal(asked,3);
 console.log('ok');await ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
