// A phone, as far as Chromium can play one: its keyboard is played by a `visualViewport` that this test makes smaller.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');
const UA='Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
const SEEN={content:`(()=>{const real=visualViewport,to=new EventTarget();let kept=null;self.keyboard=(height,offsetTop=0)=>{kept=height?{height,offsetTop}:null;to.dispatchEvent(new Event('resize'));};
 for(const name of ['height','offsetTop','scale'])Object.defineProperty(to,name,{get:()=>kept?.[name]??real[name]});Object.defineProperty(self,'visualViewport',{value:to,configurable:true});})()`};
(async()=>{const d='/tmp/w/d/phone';fs.rmSync(d,{recursive:true,force:true});
 const t=await L.open(d,{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true,userAgent:UA});
 await t.ctx.addInitScript(SEEN);await t.p.reload();await t.idle();
 const shot=n=>t.p.screenshot({path:`/tmp/w/phone-${n}.png`}),box=s=>t.p.locator(s).last().boundingBox();
 await shot(1);await t.run('help');
 // The keyboard as iOS 26 tells of it: 511 px are seen, moved down by 301, and its bar covers the last 58 of them.
 await t.p.evaluate(()=>keyboard(511,301));await t.p.waitForTimeout(200);await shot(2);
 let b=await t.p.locator('#desk').boundingBox();assert.deepEqual([b.y,b.height],[301,451]);b=await box('.live');assert(b.y>=301&&b.y+b.height<=301+511-58,'the prompt is seen: '+JSON.stringify(b));
 // Who has scrolled back stays there when the page moves or is touched.
 await t.p.evaluate(()=>{document.querySelector('.term').scrollTop=0;keyboard(511,290)});await t.p.locator('.term').click({position:{x:200,y:60}});assert.equal(await t.p.evaluate(()=>document.querySelector('.term').scrollTop),0);
 await t.p.evaluate(()=>keyboard(0));await t.p.waitForTimeout(100);
 b=await t.p.locator('#desk').boundingBox();assert.equal(b.y,0);assert.equal(b.height,812);
 console.log('phone ok');await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)});
