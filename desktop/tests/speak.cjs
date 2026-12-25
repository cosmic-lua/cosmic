// The microphone in the bar of a phone, with a recognition that this test plays, as Chromium has none that works alone; then one that
// refuses, as in an installed page of an older iOS. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');
const UA='Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
const PLAYED={content:`self.SpeechRecognition=class{constructor(){self.live=this;this.log=[]}start(){this.log.push('start')}stop(){this.log.push('stop');if(!self.deaf)setTimeout(()=>this.onend?.())}abort(){this.log.push('abort')}
 says(...all){this.onresult({results:all.map(transcript=>[{transcript}])})}};delete self.webkitSpeechRecognition;`};
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/speak',{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true,userAgent:UA,args:['--use-fake-device-for-media-stream','--use-fake-ui-for-media-stream']}),{p,ctx}=t;
 let text=' Draw a clock. ',asked=0;const cors={'access-control-allow-origin':'*','access-control-allow-headers':'*'};
 await ctx.route(/audio\/transcriptions/,r=>{if(r.request().method()==='OPTIONS')return r.fulfill({status:204,headers:cors});asked++;return r.fulfill({status:200,headers:{...cors,'content-type':'application/json'},body:JSON.stringify({text})});});
 await ctx.addInitScript(PLAYED);await p.reload();await t.idle();await p.waitForTimeout(1500);await p.evaluate(()=>document.activeElement.blur());
 const field=p.locator('#said textarea'),send=p.locator('#said .main'),mine=()=>p.locator('.mine').allInnerTexts(),log=()=>p.evaluate(()=>live.log.join()),shut=async()=>{await p.waitForFunction(()=>!document.querySelector('#said:popover-open'));};
 // The words come while they are said, and go nowhere by themselves.
 await p.locator('#speak').tap();assert.equal(await log(),'start');await p.evaluate(()=>live.says('Make the'));assert.equal(await field.inputValue(),'Make the');
 await p.evaluate(()=>live.says('Make the stars blue',' and add a moon'));assert.equal(await field.inputValue(),'Make the stars blue and add a moon');assert.equal(await p.evaluate(()=>document.activeElement.localName),'button','no keyboard');
 await p.screenshot({path:require('./lib.cjs').dir+'/speak.png'});
 // Who corrects them is not written over.
 await field.fill('Make the stars red');await p.evaluate(()=>live.says('Make the stars blue and more'));assert.equal(await field.inputValue(),'Make the stars red');assert.equal(await log(),'start,abort');assert.deepEqual(await mine(),[]);
 // They go to the agent of the terminal, also where the shell would run them; what is typed there stays.
 await p.evaluate(()=>{document.querySelector('.front .live input').value='draft'});await field.fill('ls the files');await send.tap();await shut();
 await p.waitForFunction(()=>/✦ ls the files/.test(document.querySelector('.term').innerText));assert.equal(await p.inputValue('.front .live input'),'draft');await p.waitForFunction(()=>/done/.test(document.querySelector('.term .theirs')?.innerText));
 await p.fill('.front .live input','');await p.evaluate(()=>document.activeElement.blur());
 // A chat in front gets them, though the browser never tells of the end.
 await t.type('open chat');await p.waitForSelector('.front .say textarea');await p.waitForTimeout(1000);await p.evaluate(()=>{self.deaf=true;document.activeElement.blur()});
 await p.locator('#speak').tap();await p.evaluate(()=>live.says('hello there'));await send.tap();await shut();await p.waitForFunction(()=>[...document.querySelectorAll('.front .mine')].some(node=>node.textContent==='hello there'));
 // One that is cancelled is over.
 await p.locator('#speak').tap();await p.evaluate(()=>live.says('never mind'));await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();assert.match(await log(),/abort/);await p.evaluate(()=>live.says('never mind this'));
 await p.locator('#speak').tap();assert.equal(await field.inputValue(),'');
 // One that refuses: the sound is recorded, and Send waits for its words.
 await p.evaluate(()=>{live.onerror({error:'service-not-allowed'});live.onend()});await p.waitForSelector('#said .ear.on');await p.waitForTimeout(600);await send.tap();await shut();
 await p.waitForFunction(()=>[...document.querySelectorAll('.front .mine')].some(node=>node.textContent==='Draw a clock.'));assert.equal(asked,1);
 // From then on it is not asked again.
 await p.evaluate(()=>{live.log=[]});await p.locator('#speak').tap();await p.waitForSelector('#said .ear.on');assert.equal(await log(),'');await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await p.waitForTimeout(400);assert.equal(asked,1,'what is cancelled goes to nobody');
 console.log('speak ok');await ctx.close();
})().catch(e=>{console.log(e);process.exit(1);});
