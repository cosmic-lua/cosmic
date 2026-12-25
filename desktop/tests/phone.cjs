// A phone, as far as Chromium can play one: its keyboard is played by a `visualViewport` that this test makes smaller.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');
const UA='Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
const SEEN={content:`(()=>{const real=visualViewport,to=new EventTarget();let kept=null;self.keyboard=(height,offsetTop=0)=>{kept=height?{height,offsetTop}:null;to.dispatchEvent(new Event('resize'));};
 for(const name of ['height','offsetTop','scale'])Object.defineProperty(to,name,{get:()=>kept?.[name]??real[name]});Object.defineProperty(self,'visualViewport',{value:to,configurable:true});})()`};
(async()=>{const d=L.dir+'/phone';fs.rmSync(d,{recursive:true,force:true});
 const t=await L.open(d,{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true,userAgent:UA});
 await t.ctx.addInitScript(SEEN);await t.p.reload();await t.idle();
 const shot=n=>t.p.screenshot({path:`${L.dir}/phone-${n}.png`}),box=s=>t.p.locator(s).last().boundingBox();
 await shot(1);const help=await t.run('help');
 assert(help.split('\n').every(line=>line.length<=43),'help fits');
 // The keyboard as iOS 26 tells of it: 443 px are seen, which end above its bar.
 await t.p.evaluate(()=>keyboard(443,301));await t.p.waitForTimeout(200);await shot(2);
 let b=await t.p.locator('#desk').boundingBox();assert.deepEqual([b.y,b.height],[301,443]);b=await box('.live');assert(b.y>=301&&b.y+b.height<=301+443,'the prompt is seen: '+JSON.stringify(b));
 // Who has scrolled back stays there when the page moves or is touched.
 await t.p.evaluate(()=>{document.querySelector('.term').scrollTop=0;keyboard(443,290)});await t.p.locator('.term').click({position:{x:200,y:60}});assert.equal(await t.p.evaluate(()=>document.querySelector('.term').scrollTop),0);
 await t.p.evaluate(()=>keyboard(0));await t.p.waitForTimeout(100);
 b=await t.p.locator('#desk').boundingBox();assert.equal(b.y,0);assert.equal(b.height,812);
 // Windows: a stack, one of them open.
 assert.equal(await t.p.locator('.first > header').isVisible(),false,'one window needs no bar');
 await t.run('open files');await t.run('edit sky.tl');await t.run('open terminal');await t.p.waitForTimeout(600);await shot(3);
 const tall=()=>t.p.evaluate(()=>[...document.querySelectorAll('.window')].sort((a,b)=>a.getBoundingClientRect().y-b.getBoundingClientRect().y).map(w=>[w.querySelector('h2').textContent,Math.round(w.getBoundingClientRect().height)]));
 assert.deepEqual(await tall(),[['Terminal',44],['Files',44],['sky.tl',44],['Terminal 2',680]]);
 await t.p.touchscreen.tap(60,44+22);await t.p.waitForTimeout(150);await shot(4);
 assert.deepEqual(await tall(),[['Terminal',44],['Files',680],['sky.tl',44],['Terminal 2',44]]);
 await t.p.locator('.window.front .close').tap();await t.p.locator('.window.first > header').tap();await t.p.waitForTimeout(150);
 assert.deepEqual((await tall()).map(([name])=>name),['Terminal','sky.tl','Terminal 2']);assert.equal((await tall())[0][1],724);
 assert.equal(await t.p.evaluate(()=>document.activeElement.tagName),'BODY','a bar opens no keyboard');
 // The row of keys, and what iOS makes of quotes.
 await t.p.locator('.first .term').tap();await t.p.evaluate(()=>keyboard(443,0));await t.p.waitForTimeout(150);
 assert.deepEqual((await tall()).slice(1),[['sky.tl',24],['Terminal 2',24]]);
 // On its side, a phone leaves little: the row of keys is still whole.
 await t.p.evaluate(()=>keyboard(150,0));b=await t.p.locator('#keys').boundingBox();assert(b.y+b.height<=150.5,JSON.stringify(b));await t.p.evaluate(()=>keyboard(443,0));
 const line=t.p.locator('.first .live input'),key=name=>t.p.locator('#keys').getByRole('button',{name,exact:true}).tap();
 await t.p.keyboard.type('ls sk');await key('tab');await t.p.waitForFunction(()=>document.querySelector('.first .live input').value==='ls sky.tl ',null,{timeout:3000}).catch(async()=>{await shot('tab');throw new Error('tab: '+JSON.stringify(await line.inputValue())+await t.p.evaluate(()=>document.activeElement.outerHTML+tab.front().idle))});
 await key('|');await key('~');assert.equal(await line.inputValue(),'ls sky.tl |~');await shot(5);
 await key('ctrl');await key('/');await t.p.keyboard.press('Backspace');await t.p.keyboard.type('u');assert.equal(await line.inputValue(),'ls sky.tl |~u','another key ends ctrl');
 await key('ctrl');await t.p.keyboard.type('u');assert.equal(await line.inputValue(),'');
 await key('Line before');assert.equal(await line.inputValue(),'open terminal');await line.fill('');
 await t.p.evaluate(()=>{const at=document.activeElement;for(const one of ['echo ','\u201c','a','\u201d',' ','\u2014'])document.execCommand('insertText',false,one)});
 assert.equal(await line.inputValue(),'echo "a" --');assert(await line.evaluate(node=>node===document.activeElement),'the field keeps the keyboard');
 await t.p.keyboard.press('Enter');await t.p.waitForTimeout(300);
 // The keyboard goes along to another terminal, and goes away with a window that has no line to type.
 await t.p.evaluate(()=>[...document.querySelectorAll('.window > header')].at(-1).click());
 assert.deepEqual(await t.p.evaluate(()=>[document.activeElement.tagName,document.activeElement.closest('.window').querySelector('h2').textContent]),['INPUT','Terminal 2']);
 await t.type('edit lost.tl');await t.p.waitForFunction(()=>document.querySelector('.front h2').textContent==='lost.tl',null,{timeout:3000});assert.equal(await t.p.evaluate(()=>document.activeElement.tagName),'BODY');
 await t.p.evaluate(()=>keyboard(0));await t.p.reload();await t.idle();await t.p.waitForTimeout(500);await shot(6);
 console.log('phone ok');await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)});
