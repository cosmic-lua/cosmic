// The microphone of a talk on a computer, which writes down by itself what is said, with a worker and a graphics chip that this test plays:
// voice-chip.cjs has the real ones. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');
const WORKER=`Object.defineProperty(navigator,'gpu',{value:{requestAdapter:async()=>({info:{},features:new Set()})}});const wait=ms=>new Promise(done=>setTimeout(done,ms));
 self.onmessage=async({data:{id,sound}})=>{const {KEEP,files}=await import('/voice.js');
  if(!sound){postMessage({part:.5});await wait(SLOW);const cache=await caches.open(KEEP);for(const {url} of Object.values(await files()))await cache.put(url,new Response('x'));return postMessage({id,words:''});}
  await wait(LATE);postMessage({id,words:sound.length<16000?'draw':'Draw a clock.'});};`;
const CHIP={content:`self.chip=()=>localStorage.chip??'real';Object.defineProperty(navigator,'gpu',{value:{requestAdapter:async()=>chip()==='none'?null:{info:{isFallbackAdapter:chip()==='played'},features:new Set()}}});`};
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/voice',{args:['--use-fake-device-for-media-stream','--use-fake-ui-for-media-stream']}),{p,ctx}=t,left=[];let worker=WORKER,slow=600,late=50;
 await ctx.route(/\/voice-worker\.js$/,r=>r.fulfill({contentType:'text/javascript',body:worker.replace('SLOW',slow).replace('LATE',late)}));ctx.on('request',r=>{if(r.method()==='POST'&&!/chat\/completions|\/models/.test(r.url()))left.push(r.url());});
 const ear=p.locator('.message .ear'),field=p.locator('.message textarea'),offer=p.locator('.hearer:has(button)'),rests=()=>p.waitForFunction(()=>{const ear=document.querySelector('.message .ear');return !ear.disabled&&!ear.matches('.on');});
 const again=async()=>{await p.reload();await t.idle();if(!await p.locator('.message textarea').count())await t.type('open chat');await p.waitForSelector('.message textarea');await p.waitForTimeout(800);};
 // No microphone where there is no chip, or one that the processor plays.
 await ctx.addInitScript(CHIP);for(const chip of ['none','played']){await p.evaluate(chip=>{localStorage.chip=chip},chip);await again();assert.equal(await ear.isVisible(),false,chip);}
 await p.evaluate(()=>{delete localStorage.chip});await again();assert.equal(await ear.isVisible(),true);
 // The first press offers to load the model, once, and hears nothing.
 for(const _ of [1,2]){await ear.click();await offer.waitFor();await rests();}
 assert.equal(await offer.count(),1);assert.match(await offer.innerText(),/Load 3\d\d MB/);assert.equal(await p.locator('.ear.on').count(),0);
 await p.screenshot({path:require('./lib.cjs').dir+'-voice.png'});
 await offer.getByRole('button',{name:'Not now'}).click();assert.equal(await offer.count(),0);await ear.click();
 await offer.getByRole('button',{name:'Load'}).click();await p.waitForFunction(()=>document.querySelector('.hearer button')?.textContent==='50%');await offer.waitFor({state:'detached'});await p.waitForFunction(()=>/The model is here/.test(document.querySelector('.told').innerText));
 // The words come while they are said, after what stands there, and the full stop when they end.
 await field.fill('Now:');await ear.click();await p.waitForFunction(()=>document.querySelector('.message textarea').value==='Now: draw');await p.waitForFunction(()=>document.querySelector('.message textarea').value==='Now: Draw a clock');assert.equal(await p.locator('.ear.on').count(),1);
 await ear.click();await rests();assert.equal(await field.inputValue(),'Now: Draw a clock.');
 // Who types meanwhile is not written over.
 await ear.click();await p.waitForSelector('.ear.on');await field.fill('mine');await rests();await p.waitForTimeout(700);assert.equal(await field.inputValue(),'mine');
 // Send waits for the last words.
 await field.fill('');await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(1500);await p.locator('.message .main').click();await p.waitForFunction(()=>[...document.querySelectorAll('.mine, .told .page > blockquote')].some(node=>node.textContent.trim()==='Draw a clock.'));
 // A stop lets the microphone go, also while the model is made ready.
 const LISTENS=()=>{const was=navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);navigator.mediaDevices.getUserMedia=async how=>self.stream=await was(how);},gone=()=>p.waitForFunction(()=>stream.getTracks().every(track=>track.readyState==='ended'),null,{timeout:1500});
 slow=4000;await again();await p.evaluate(LISTENS);await ear.click();await p.waitForFunction(()=>self.stream);await p.waitForTimeout(1000);await ear.click();await gone();assert.equal(await ear.innerText(),'…');await rests();
 await p.evaluate(()=>{self.stream=null});await ear.click();await p.waitForFunction(()=>self.stream);await p.evaluate(()=>document.querySelector('.told').closest('.window').querySelector('.close').click());await gone();
 // Send does not go without the words that a model which hangs owes.
 slow=10;late=1e6;await again();await p.evaluate(async()=>{(await import('/voice.js')).Recognition.last=800;});await field.fill('First.');await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(1000);
 const sent=await p.locator('.told .page > blockquote').count();await p.locator('.message .main').click();await p.waitForFunction(()=>/did not write down the last words/.test(document.querySelector('.told').innerText));await rests();assert.equal(await field.inputValue(),'First.');assert.equal(await p.locator('.told .page > blockquote').count(),sent);
 // The next press starts another model.
 late=50;await field.fill('');await ear.click();await p.waitForFunction(()=>document.querySelector('.message textarea').value==='Draw a clock');await ear.click();await rests();
 // One that the person does not let hear says so.
 await p.evaluate(()=>{navigator.mediaDevices.getUserMedia=async()=>{throw new DOMException('no','NotAllowedError');};});await ear.click();await p.waitForFunction(()=>/allow the microphone for it, beside its address/.test(document.querySelector('.told').innerText));await rests();
 // What the disk has no room for serves all the same.
 late=50;await again();await field.fill('');await p.evaluate(async()=>{await caches.delete('voice');Cache.prototype.match=async()=>undefined;});await ear.click();await offer.getByRole('button',{name:'Load'}).click();await offer.waitFor({state:'detached'});await ear.click();await p.waitForFunction(()=>document.querySelector('.message textarea').value==='Draw a clock');await ear.click();await rests();assert.equal(await field.inputValue(),'Draw a clock.');
 // A page that comes again asks for nothing more, and a fault is told.
 worker='throw new Error("broken")';await again();await field.fill('kept');await ear.click();
 await p.waitForFunction(()=>/This computer did not write it down/.test(document.body.innerText));await rests();assert.equal(await field.inputValue(),'kept');assert.equal(await offer.count(),0);
 assert.deepEqual(left,[],'no sound left the page');
 console.log('ok');await ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
