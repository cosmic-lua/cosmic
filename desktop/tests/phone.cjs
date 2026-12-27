// A phone, as far as Chromium can play one: its keyboard is played by a `visualViewport` that this test makes smaller.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');
const UA='Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
const SEEN={content:`(()=>{const real=visualViewport,to=new EventTarget();let kept=null;self.keyboard=(height,offsetTop=0)=>{kept=height?{height,offsetTop}:null;to.dispatchEvent(new Event('resize'));};
 for(const name of ['height','offsetTop','scale'])Object.defineProperty(to,name,{get:()=>kept?.[name]??real[name]});Object.defineProperty(self,'visualViewport',{value:to,configurable:true});})()`};
(async()=>{const d=L.dir+'/phone';fs.rmSync(d,{recursive:true,force:true});
 const t=await L.open(d,{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true,userAgent:UA});
 await t.ctx.addInitScript(SEEN);await t.p.reload();await t.idle();
 const shot=n=>t.p.screenshot({path:`${L.dir}/phone-${n}.png`}),box=s=>t.p.locator(s).last().boundingBox();
 await shot(1);const help=await t.run('help'),wide=await t.p.evaluate(()=>tab.front().cells().columns);
 assert(help.split('\n').every(line=>line.length<=wide),`${wide}: ${help}`);
 // The keyboard as iOS 26 tells of it: 443 px are seen, which end above its bar.
 await t.p.evaluate(()=>keyboard(443,301));await t.p.waitForTimeout(200);await shot(2);
 let b=await t.p.locator('#desk').boundingBox();assert.deepEqual([b.y,b.height],[301,443]);b=await box('.live');assert(b.y>=301&&b.y+b.height<=301+443,'the prompt is seen: '+JSON.stringify(b));
 // Who has scrolled back stays there when the page moves or is touched.
 await t.p.evaluate(()=>{document.querySelector('.term').scrollTop=0;keyboard(443,290)});await t.p.locator('.term').click({position:{x:200,y:60}});assert.equal(await t.p.evaluate(()=>document.querySelector('.term').scrollTop),0);
 await t.p.evaluate(()=>keyboard(0));await t.p.waitForTimeout(100);
 b=await t.p.locator('#desk').boundingBox();assert.equal(b.y,0);assert.equal(b.height,812);
 // A swipe that goes past the end: the page is put back once, when all is still, and the end of the text comes in sight only then. A test has no
 // iOS that moves the page, so this plays what the browser tells of it. A finger that never leaves holds nothing up.
 const moves=await t.p.evaluate(async()=>{const real=self.scrollTo,wait=ms=>new Promise(done=>setTimeout(done,ms));let count=0;self.scrollTo=()=>{count++;};
  for(let i=0;i<8;i++){keyboard(812,5+i);await wait(20);}const during=count;await wait(400);keyboard(0);self.scrollTo=real;return [during,count];});assert.deepEqual(moves,[0,1]);
 const glides=await t.p.evaluate(async()=>{const {node,out}=tab.front(),wait=ms=>new Promise(done=>setTimeout(done,ms)),left=()=>Math.round(node.scrollHeight-node.scrollTop-node.clientHeight),more=document.createElement('div');more.style.height='900px';
  tab.front().down();await wait(100);node.dispatchEvent(new Event('touchmove'));out.append(more);await wait(60);const under=left();node.dispatchEvent(new Event('scroll'));await wait(110);const gliding=left();await wait(300);const still=left();more.style.height='950px';await wait(100);const after=left();more.remove();return [under>0,gliding>0,still<2,after<2];});assert.deepEqual(glides,[true,true,true,true]);
 // Windows: one has the screen, and its bar is at the bottom. All of them are a list, which a tap on the bar opens.
 const front=()=>t.p.evaluate(()=>document.querySelector('.window.front h2').textContent),list=t.p.locator('#windows'),rows=()=>list.locator('.to').allInnerTexts();
 await t.run('open files');await t.run('edit sky.tl');await t.run('open terminal');await t.p.waitForTimeout(600);await shot(3);
 const seen=()=>t.p.evaluate(()=>[...document.querySelectorAll('.window')].map(w=>{const {y,width,height}=w.getBoundingClientRect(),shown=[w,...w.children].some(node=>getComputedStyle(node).visibility==='visible');return [w.querySelector('h2').textContent,shown,y,width,height].join()}));
 assert.deepEqual(await seen(),['Terminal','Files','sky.tl','Terminal 2'].map(name=>`${name},${name==='Terminal 2'},0,402,812`));
 b=await box('.front > header');assert.deepEqual([b.y,b.height],[760,52]);
 await t.p.locator('#all').tap();await t.p.waitForTimeout(150);await shot(4);assert.deepEqual((await rows()).map(text=>text.trim()),['Terminal','Files','sky.tl','Terminal 2']);
 assert.equal(await list.locator('.off').count(),4,'each closes, the last terminal too');
 await list.locator('.new').getByRole('button',{name:'machines',exact:true}).tap();await t.p.waitForFunction(()=>document.querySelector('.front h2').textContent==='Machines');assert.equal(await list.isVisible(),false);await t.p.locator('#all').tap();await list.getByRole('button',{name:'Close Machines'}).tap();
 await list.getByRole('button',{name:'Files',exact:true}).first().tap();assert.equal(await front(),'Files');assert.equal(await list.isVisible(),false);
 await t.p.locator('.front h2').tap();await list.getByRole('button',{name:'Close Files'}).tap();assert.deepEqual((await rows()).map(text=>text.trim()),['Terminal','sky.tl','Terminal 2']);assert(await list.isVisible(),'it stays for the next');
 // A tap beside it closes it, and does nothing to what is below.
 await list.evaluate(node=>node.hidePopover());await t.p.evaluate(()=>{self.met=[];for(const what of ['pointerdown','mousedown','click'])document.querySelector('#desk').addEventListener(what,()=>met.push(what),true)});await t.p.locator('#all').tap();
 await list.waitFor();await t.p.touchscreen.tap(200,60);assert.equal(await list.isVisible(),false);await t.p.waitForTimeout(400);assert.deepEqual(await t.p.evaluate(()=>met),[]);
 // A window that closes while the list stands is not shown by its row.
 await t.type('open files');await t.p.waitForFunction(()=>document.querySelector('.front h2').textContent==='Files');await t.p.locator('#all').tap();await list.waitFor();
 await t.p.evaluate(()=>[...document.querySelectorAll('.window')].find(w=>w.querySelector('h2').textContent==='sky.tl').querySelector('.close').click());await list.getByRole('button',{name:'sky.tl',exact:true}).tap();
 assert(await list.isVisible());assert.deepEqual((await rows()).map(text=>text.trim()),['Terminal','Terminal 2','Files']);assert.equal(await t.p.locator('.window.front').count(),1);
 // Whose a window is stays in sight beside a long name, whatever desktop.css says; so does the button, and what is behind stays there.
 const css=text=>t.p.evaluate(text=>tab.kernel.write('desktop.css',new TextEncoder().encode(text)),text);
 await list.getByRole('button',{name:'Close Files'}).tap();await list.getByRole('button',{name:'Terminal 2',exact:true}).tap();
 await t.p.evaluate(()=>{const w=document.querySelector('.window.front');w.classList.add('agents');tab.desk.windows().find(({node})=>node===w).title('A name that is as long as a name can be, and longer')});
 await css(':root { --paper: rgb(1, 2, 3) } small, #all { display: none !important } .window * { visibility: visible !important } #all { left: 200px !important } #all::before { position: fixed; inset: 0; width: auto } #windows { --link: transparent; opacity: 0 }');await t.p.waitForFunction(()=>getComputedStyle(document.documentElement).getPropertyValue('--paper')==='rgb(1, 2, 3)',null,{timeout:5000});
 b=await t.p.locator('#all').boundingBox();assert.deepEqual([b.x,b.y,b.width],[0,760,62]);assert(!await t.p.evaluate(()=>document.elementFromPoint(200,300).closest('#all')),'nor is it larger');
 await t.p.locator('#all').tap();const whose=await list.locator('small',{hasText:'Agent'}).boundingBox();assert(whose.x>200&&whose.x+whose.width<=402-52,JSON.stringify(whose));await shot('whose');assert.deepEqual(await list.evaluate(node=>[getComputedStyle(node).opacity,getComputedStyle(node.querySelector('small')).color]),['1','rgb(105, 177, 255)']);
 await list.getByRole('button',{name:'Terminal',exact:true}).tap();await t.p.waitForTimeout(100);assert.equal(await t.p.evaluate(()=>getComputedStyle([...document.querySelectorAll('.window.agents')].at(-1)).clipPath),'inset(100%)');
 await t.p.evaluate(()=>tab.kernel.remove('desktop.css'));await t.p.evaluate(()=>{const w=document.querySelector('.window.agents');w.classList.remove('agents');tab.desk.windows().find(({node})=>node===w).title('Terminal 2')});await t.p.locator('#all').tap();await list.getByRole('button',{name:'Terminal 2',exact:true}).tap();await t.type('edit sky.tl');await t.p.waitForFunction(()=>document.querySelector('.front h2').textContent==='sky.tl');
 // A swipe along the bar goes to the next window, and round; one that is short does not.
 const swipe=far=>t.p.evaluate(far=>{const at=document.querySelector('.front h2'),tell=(type,clientX)=>at.dispatchEvent(new PointerEvent(type,{clientX,clientY:780,bubbles:true}));tell('pointerdown',200);tell('pointerup',200+far)},far);
 const touch=await t.ctx.newCDPSession(t.p),finger=async far=>{const at=(type,...x)=>touch.send('Input.dispatchTouchEvent',{type,touchPoints:x.map(x=>({x,y:780}))});await at('touchStart',200);for(const part of [.3,.6,1])await at('touchMove',200+far*part);await t.p.waitForTimeout(100);await at('touchEnd');};
 await list.evaluate(node=>node.hidePopover());await t.p.locator('#all').tap();await list.getByRole('button',{name:'Terminal',exact:true}).tap();
 for(const [far,name] of [[-80,'Terminal 2'],[-80,'sky.tl'],[-80,'Terminal'],[80,'sky.tl'],[20,'sky.tl'],[-80,'Terminal']]){await finger(far);await t.p.waitForTimeout(100);assert.equal(await front(),name)}
 assert.equal(await t.p.evaluate(()=>document.activeElement.closest('.window')),null,'a swipe opens no keyboard');
 // The row of keys, and what iOS makes of quotes.
 await t.p.locator('.first .term').tap();await t.p.evaluate(()=>keyboard(443,0));await t.p.waitForTimeout(150);
 assert.equal(await t.p.locator('.front > header').isVisible(),false,'the text has the room');b=await box('.first .live');assert(b.y+b.height<=402,'the prompt is above the keys: '+JSON.stringify(b));
 // On its side, a phone leaves little: the row of keys is still whole.
 await t.p.evaluate(()=>keyboard(150,0));b=await t.p.locator('#keys').boundingBox();assert(b.y+b.height<=150.5,JSON.stringify(b));await t.p.evaluate(()=>keyboard(443,0));
 const line=t.p.locator('.first .live .entry'),key=name=>t.p.locator('#keys').getByRole('button',{name,exact:true}).tap();
 await t.p.keyboard.type('ls sk');await key('tab');await t.p.waitForFunction(()=>document.querySelector('.first .live .entry').value==='ls sky.tl ',null,{timeout:3000}).catch(async()=>{await shot('tab');throw new Error('tab: '+JSON.stringify(await line.inputValue())+await t.p.evaluate(()=>document.activeElement.outerHTML+tab.front().idle))});
 await key('|');await key('~');assert.equal(await line.inputValue(),'ls sky.tl |~');await shot(5);
 await key('ctrl');await key('/');await t.p.keyboard.press('Backspace');await t.p.keyboard.type('u');assert.equal(await line.inputValue(),'ls sky.tl |~u','another key ends ctrl');
 await key('ctrl');await t.p.keyboard.type('u');assert.equal(await line.inputValue(),'');
 await key('Line before');assert.equal(await line.inputValue(),'open terminal');await line.fill('');
 await t.p.evaluate(()=>{const at=document.activeElement;for(const one of ['echo ','\u201c','a','\u201d',' ','\u2014'])document.execCommand('insertText',false,one)});
 assert.equal(await line.inputValue(),'echo "a" --');assert(await line.evaluate(node=>node===document.activeElement),'the field keeps the keyboard');
 // Lines that are dropped, or that a keyboard puts in at once, are one line that waits, with nothing unseen in it.
 await line.fill('');await line.evaluate(node=>{node.value='echo one\ntouch unseen.txt';node.dispatchEvent(new InputEvent('input',{inputType:'insertFromDrop',bubbles:true}));});
 assert.equal(await line.inputValue(),'echo one touch unseen.txt');assert(!await t.p.evaluate(()=>tab.kernel.bytes('unseen.txt').then(x=>!!x,()=>false)));
 // A keyboard that enters a line with no key for it does so once.
 await line.fill('echo x >> lines.txt');assert(await line.evaluate(node=>!node.dispatchEvent(new InputEvent('beforeinput',{inputType:'insertLineBreak',bubbles:true,cancelable:true}))));await t.p.waitForTimeout(500);
 assert.equal(await t.p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('lines.txt'))),'x\n');
 await t.p.keyboard.press('Enter');await t.p.waitForTimeout(300);
 // A long press selects the word there while the keyboard is open, which iOS does not do by itself, and the tap after it is none.
 const press=async(ms,far=0)=>t.p.evaluate(async([ms,far])=>{const out=document.querySelector('.first .term > span'),walk=document.createTreeWalker(out,4);let node;while((node=walk.nextNode()))if(/cosmic/.test(node.data))var last=node;
  const range=document.createRange(),i=last.data.indexOf('cosmic');range.setStart(last,i);range.setEnd(last,i+6);out.parentNode.scrollTop+=range.getBoundingClientRect().top-120;const {x,y}=range.getBoundingClientRect(),target=last.parentElement;
  const send=(name,x)=>target.dispatchEvent(new TouchEvent(name,{bubbles:true,cancelable:true,touches:name==='touchend'?[]:[new Touch({identifier:1,target,clientX:x+9,clientY:y+6})]}));
  send('touchstart',x);if(far)send('touchmove',x+far);await new Promise(done=>setTimeout(done,ms));return [!send('touchend',x),getSelection().toString(),document.activeElement===document.body];},[ms,far]);
 await line.focus();assert.deepEqual(await press(100),[false,'',false],'a tap stays one');assert.deepEqual(await press(600,30),[false,'',false],'and a swipe');
 const held=await press(600);assert(held[0]&&held[2]&&/cosmic/.test(held[1]),JSON.stringify(held));await t.p.evaluate(()=>getSelection().removeAllRanges());await line.focus();
 // What is chosen in the text has the focus alone: iOS would else bring its keyboard back over it.
 await t.p.evaluate(()=>getSelection().selectAllChildren(document.querySelector('.first .term > span')));await t.p.waitForFunction(()=>document.activeElement===document.body);
 assert(await t.p.evaluate(()=>getSelection().toString().length>0),'the choice stays');await t.p.evaluate(()=>getSelection().removeAllRanges());await line.focus();
 // What selected text can do stands at the end of what is seen: over the keys, and over the bar once the keyboard is gone.
 const offers=async()=>{await t.p.evaluate(()=>{getSelection().removeAllRanges();getSelection().selectAllChildren(document.querySelector('.first .term > span'));});await t.p.waitForSelector('#selected:not([hidden])');const b=await box('#selected');await t.p.evaluate(()=>getSelection().removeAllRanges());return [b.x,b.width,b.y+b.height];};
 assert.deepEqual(await offers(),[0,402,443]);await t.p.evaluate(()=>keyboard(0));await offers();await t.p.waitForFunction(()=>{const one=document.querySelector('#selected'),bar=[...document.querySelectorAll('.front #words, .front > header')].filter(one=>one.checkVisibility()).at(-1);return !one.hidden&&Math.abs(one.getBoundingClientRect().bottom-bar.getBoundingClientRect().top)<1;});await t.p.evaluate(()=>keyboard(443,0));await line.focus();
 // The keyboard goes along to another terminal, and goes away with a window that has no line to type.
 await swipe(-80);
 assert.deepEqual(await t.p.evaluate(()=>[document.activeElement.tagName,document.activeElement.closest('.window').querySelector('h2').textContent]),['TEXTAREA','Terminal 2']);
 await t.type('edit lost.tl');await t.p.waitForFunction(()=>document.querySelector('.front h2').textContent==='lost.tl',null,{timeout:3000});assert.equal(await t.p.evaluate(()=>document.activeElement.tagName),'BODY');
 await t.p.evaluate(()=>keyboard(0));await t.p.reload();await t.idle();await t.p.waitForTimeout(500);await shot(6);
 console.log('phone ok');await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)});
