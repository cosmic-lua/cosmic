// The pen: marks over the windows and the desktop, and the file marks.svg. Needs `node desktop/serve.mjs`.
const L=require('./lib.cjs'),{start}=require('./agent.cjs');
const ok=(name,cond,seen)=>{console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
/** What the tests at a desk and on a phone both do. */
const hands=p=>{
 const wait=ms=>p.waitForTimeout(ms),press=name=>p.locator('.pens').getByRole('button',{name,exact:true}).click();
 return {wait,press,middle,
  file:()=>p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('marks.svg')??new Uint8Array())),
  put:(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),
  begin:()=>p.locator('.window.front .pencil').click(),
  /** Where `what` is seen first within `where`. */
  word:(where,what)=>p.evaluate(([where,what])=>{for(const root of document.querySelectorAll(where)){const walk=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);while(walk.nextNode()){const i=walk.currentNode.data.indexOf(what);if(i<0)continue;const range=document.createRange();range.setStart(walk.currentNode,i);range.setEnd(walk.currentNode,i+what.length);const {x,y,width,height}=range.getBoundingClientRect();if(width)return {x,y,width,height};}}},[where,what]),
  ring:({x,y,width,height},more=7)=>Array.from({length:25},(_,i)=>[x+width/2+(width/2+more)*Math.cos(i*Math.PI/12),y+height/2+(height/2+more)*Math.sin(i*Math.PI/12)]),
  stroke:async points=>{await p.mouse.move(...points[0]);await p.mouse.down();for(const at of points.slice(1))await p.mouse.move(...at,{steps:2});await p.mouse.up();await wait(300);},
  /** Where the marks are seen that `where` holds. */
  seen:where=>p.evaluate(where=>[...document.querySelectorAll(where+' [data-mark]')].map(node=>{const {x,y,width,height}=node.getBoundingClientRect();return {x:x+width/2,y:y+height/2};}),where),
  titles:async function(){return [...(await this.file()).matchAll(/<title>(.*?)<\/title>/g)].map(([,text])=>text.replaceAll('&quot;','"'));}};
};
const near=(one,other,by=3)=>!!one&&!!other&&Math.abs(one.x-other.x)<=by&&Math.abs(one.y-other.y)<=by,middle=({x,y,width,height})=>({x:x+width/2,y:y+height/2});
const code=Array.from({length:60},(_,i)=>`local n${i} = ${i} * 2`).join('\n')+'\n';
const desk=async()=>{
 const t=await start(L.dir+'/marks'),{p}=t,h=hands(p),{wait,press,file,put,word,ring,stroke,seen}=h,problems=[];p.on('pageerror',error=>problems.push(error.message));
 await put('a.tl',code);await t.type('edit a.tl');await p.waitForSelector('.editor textarea');await wait(1000);
 const lines='.window.front .colors',scroll=top=>p.evaluate(top=>{document.querySelector('.editor textarea').scrollTop=top;},top).then(()=>wait(150));
 ok('no file before the first mark',await file()==='');
 await h.begin();ok('the pencil brings the pen',await p.locator('#pen').isVisible());
 await stroke(ring(await word(lines,'n4')));let titles=await h.titles();
 ok('a ring says what it is around',/^a ring around "n4" in window \S+ \(a\.tl\), line 5$/.test(titles[0]),titles);ok('and is where it was drawn',near((await seen('.window.front'))[0],middle(await word(lines,'n4'))),await seen('.window.front'));
 const n9=await word(lines,'n9'),said=await word('.first .term','commands');
 await stroke([[said.x+4,said.y+said.height/2],[700,500],[n9.x-3,n9.y+9]]);titles=await h.titles();
 ok('a line across two windows is on the desktop',/^a line from "commands\.?" in window \S+ \(Terminal\) to "(local|n9)" in window \S+ \(a\.tl\), line 10$/.test(titles[1])&&(await seen('#marks')).length===1,titles);
 await press('Text');await p.mouse.click(n9.x+200,n9.y+8);await p.keyboard.type('why <2>?');await p.keyboard.press('Enter');await wait(300);titles=await h.titles();
 ok('a note is beside its line',/^the note "why &lt;2(&gt;|>)\?" beside "local n9 = 9 \* 2" in window \S+ \(a\.tl\), line 10$/.test(titles[2]),titles);
 await p.screenshot({path:L.dir+'/marks-1.png'});
 await press('Done');ok('and the desktop is at hand again',!await p.locator('#pen').isVisible()&&await p.evaluate(()=>!!document.elementFromPoint(900,300).closest('.window')));
 await scroll(60);ok('marks scroll with the text',near((await seen('.window.front'))[0],middle(await word(lines,'n4'))));
 const bar=await p.locator('.window.front > header h2').boundingBox();await p.mouse.move(bar.x+20,bar.y+9);await p.mouse.down();await p.mouse.move(bar.x-80,bar.y+59,{steps:4});await p.mouse.up();await wait(200);
 ok('and go with their window',near((await seen('.window.front'))[0],middle(await word(lines,'n4'))));
 // A mark that is drawn in scrolled text.
 await h.begin();await stroke(ring(await word(lines,'n14')));ok('one in scrolled text',/"n14".*line 15$/.test((await h.titles())[3]),await h.titles());await scroll(0);ok('stays with its word',near((await seen('.window.front'))[2],middle(await word(lines,'n14'))));
 await press('Undo');await wait(300);ok('undo',(await h.titles()).length===3);
 await press('Erase');const first=await word(lines,'n4');await stroke([[first.x-40,first.y+first.height/2],[first.x+first.width/2,first.y+first.height/2]]);titles=await h.titles();ok('the eraser takes what it touches',titles.length===2&&!/ring/.test(titles.join()),titles);
 await press('Undo');await wait(300);ok('and undo brings it back',/ring/.test((await h.titles())[0]),await h.titles());
 await press('Ask');await p.waitForSelector('#remark:not([hidden])');await p.keyboard.press('Enter');await p.waitForSelector('.ui-feed + .ui .ui-column');const quote=await p.locator('.ui-feed + .ui .ui-column').first().textContent();
 ok('Ask takes them to the chat',/a ring around "n4"[^]*- a line from[^]*- the note "why <2>\?"/.test(quote)&&!await p.locator('#pen').isVisible(),quote);
 await p.fill('.message textarea','what of these?');await p.keyboard.press('Enter');await wait(1500);ok('and the agent hears of the file',/marks\.svg/.test(t.play.heard)&&/ring around "n4"/.test(t.play.heard),t.play.heard);
 await p.locator('.window.front .close').click();
 // Nearer: a mark is where it is drawn, at each size.
 await h.begin();const n6=middle(await word('.editor .colors','n6'));await p.mouse.move(n6.x,n6.y);await p.keyboard.down('Control');for(let i=0;i<4;i++)await p.mouse.wheel(0,-40);await p.keyboard.up('Control');await wait(200);
 const large=await word('.editor .colors','n6');ok('Ctrl and the wheel zoom where the pointer is',large.width>40&&near(middle(large),n6,4),[large,n6]);
 await stroke(ring(large,12));const count=(await h.titles()).length;ok('a ring is around the same word when it is large',/^a ring around "n6"/.test((await h.titles()).at(-1)),await h.titles());ok('and stands there',near((await seen('.window:has(.editor)')).at(-1),middle(large),4));
 await p.mouse.wheel(-30,-20);await wait(100);ok('the wheel alone moves it',near(middle(await word('.editor .colors','n6')),{x:middle(large).x+30,y:middle(large).y+20},4));await p.screenshot({path:L.dir+'/marks-large.png'});
 await p.locator('.whole').click();await wait(100);ok('and back at 100%',near((await seen('.window:has(.editor)')).at(-1),middle(await word('.editor .colors','n6')),3)&&!await p.locator('.whole').isVisible());
 await p.locator('.pens').getByRole('button',{name:'Zoom in'}).click();ok('the button zooms too',await p.locator('.whole').textContent()==='150%');await press('Done');ok('Done shows all again',!await p.evaluate(()=>document.querySelector('#desk').style.transform));
 // As a file: what a program writes shows, but for what is no shape.
 const was=await file(),id=/data-window="([^"]+)"/.exec(was)[1];
 await put('marks.svg',`<svg xmlns="http://www.w3.org/2000/svg"><g data-window="${id}" transform="translate(0 0)"><circle cx="50" cy="60" r="20" stroke="red" onclick="self.bad=1"/></g><image href="https://a.example/x.png"/><script>self.bad=1</script><text x="600" y="500">hello</text></svg>`);await wait(500);
 ok('what a program draws shows',(await seen('.window')).length===1&&(await seen('#marks')).length===1&&await p.evaluate(()=>!self.bad&&!document.querySelector('#desk image, #desk [onclick]')));
 await put('marks.svg','<svg');await t.type('open pen');await p.waitForSelector('#pen:not([hidden])');await stroke([[600,700],[700,700]]);
 ok('a file that is no picture is told of, and kept',/^marks\.svg: \S/.test(await p.locator('#pen > p').textContent())&&await file()==='<svg',await p.locator('#pen > p').textContent());await press('Done');
 await t.type('rm marks.svg');await t.idle();await wait(400);ok('rm marks.svg takes them away',!(await seen('')).length);
 // Another program writes the file while a stroke is kept.
 await put('marks.svg','<svg xmlns="http://www.w3.org/2000/svg"/>');await wait(300);await p.evaluate(()=>{const k=tab.kernel,read=k.bytes.bind(k);let late=true;k.bytes=async path=>{const got=await read(path);if(path==='marks.svg'&&late){late=false;await k.write(path,new TextEncoder().encode('<svg xmlns="http://www.w3.org/2000/svg"><g transform="translate(300 40)"><circle id="other" r="9"/></g></svg>'));}return got;};});
 await t.type('open pen');await p.waitForSelector('#pen:not([hidden])');await stroke([[600,700],[700,700]]);await wait(300);
 ok('a stroke loses nothing that another wrote meanwhile',/id="other"/.test(await file())&&(await seen('#marks')).length===2,await file());ok('whose place is by its translate',(await seen('#marks')).some(at=>near(at,{x:300,y:40})),await seen('#marks'));
 // A palm beside a pen.
 await p.evaluate(()=>{const sheet=document.querySelector('#pen > svg'),tell=(type,pointerId,pointerType,clientX,clientY)=>sheet.dispatchEvent(new PointerEvent(type,{pointerId,pointerType,clientX,clientY,isPrimary:true,bubbles:true}));sheet.setPointerCapture=()=>{};tell('pointerdown',71,'pen',100,690);tell('pointermove',71,'pen',150,690);tell('pointerdown',72,'touch',900,800);tell('pointermove',72,'touch',905,800);tell('pointermove',71,'pen',200,690);tell('pointerup',72,'touch',905,800);tell('pointerup',71,'pen',200,690);delete sheet.setPointerCapture;});await wait(400);
 ok('a palm changes no stroke',/M100 690L150 690L200 690"/.test(await file()),(await file()).slice(-400));
 await press('Text');await p.mouse.click(300,720);await p.keyboard.type('sk-or-v1-0123456789abcdef no');await p.keyboard.press('Enter');await wait(300);ok('nor does a key that is typed as a note',/ no<\/text>/.test(await file())&&!/0123456789/.test(await file()),(await file()).slice(-300));await press('Done');await t.type('rm marks.svg');await t.idle();await wait(300);
 // No key goes into the file.
 await t.type('echo sk-or-v1-0123456789abcdef hello');await t.idle();await t.type('open pen');await p.waitForSelector('#pen:not([hidden])');const key=await word('.first .term > :last-child, .first .term','hello');
 await stroke([[key.x-240,key.y+key.height+1],[key.x+key.width,key.y+key.height+1]]);ok('no key goes into the file',/hello/.test(await file())&&!/0123456789/.test(await file()),await file());
 await press('Clear');await wait(300);ok('clear',await file()===''&&!(await seen('')).length);
 await p.keyboard.press('Escape');ok('Escape ends it',!await p.locator('#pen').isVisible());
 await put('marks.svg',was);await wait(300);const before=await seen('.window');await p.reload();await t.idle();await p.waitForSelector('.editor textarea');await wait(1500);
 ok('they are there after a reload',(await seen('.window')).length===before.length&&near((await seen('.window:has(.editor)'))[0],middle(await word('.editor .colors','n4'))),[before,await seen('.window')]);
 ok('no errors',!problems.length,problems);await t.ctx.close();
};
const phone=async()=>{
 const t=await start(L.dir+'/marks-phone',{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true}),{p}=t,h=hands(p);
 await h.put('a.tl',code);await t.type('edit a.tl');await p.waitForSelector('.editor textarea');await h.wait(1000);
 await p.locator('.window.front .pencil').tap();const bar=await p.locator('.pens').boundingBox();ok('phone: the buttons fit',bar.x>=0&&bar.x+bar.width<=402&&bar.y+bar.height<=812,bar);
 const touch=await t.ctx.newCDPSession(p),points=h.ring(await h.word('.window.front .colors','n4')),at=(type,...all)=>touch.send('Input.dispatchTouchEvent',{type,touchPoints:all.map(([x,y])=>({x,y}))});
 await at('touchStart',points[0]);for(const point of points.slice(1))await at('touchMove',point);await at('touchEnd');await h.wait(400);
 ok('phone: a finger draws',/ring around "n4"/.test(await h.file()),await h.file());await p.screenshot({path:L.dir+'/marks-phone.png'});
 await p.locator('.pens').getByRole('button',{name:'Text',exact:true}).tap();await p.touchscreen.tap(300,300);await p.keyboard.type('here');await p.keyboard.press('Enter');await h.wait(300);
 const was=await h.word('.window.front .colors','n4'),kept=await h.file(),two=far=>[[200-far,300],[200+far,300]];await at('touchStart',two(40)[0]);await at('touchStart',...two(40));for(const far of [50,70,90,120])await at('touchMove',...two(far));await at('touchEnd');await h.wait(200);const large=await h.word('.window.front .colors','n4');
 ok('phone: two fingers zoom, and draw nothing',large.width>was.width*2.5&&await h.file()===kept,[was,large]);await p.screenshot({path:L.dir+'/marks-phone-large.png'});ok('phone: and writes',/the note "here"/.test((await h.titles())[1]),await h.titles());await h.press('Done');
 // The keyboard takes half of the screen, played as in phone.cjs.
 await t.ctx.addInitScript(SEEN);await p.reload();await t.idle();await h.wait(1200);await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.node.querySelector('.editor'))));await h.wait(300);const low=await h.word('.window.front .colors','n24');
 await h.begin();await p.locator('.pens').getByRole('button',{name:'Text',exact:true}).tap();await p.touchscreen.tap(low.x+90,low.y+8);await p.evaluate(()=>keyboard(450));await h.wait(300);
 const field=await p.locator('#pen > input').boundingBox();await p.keyboard.type('low');await p.keyboard.press('Enter');await p.evaluate(()=>keyboard(0));await h.wait(400);
 ok('phone: a note below the keyboard is seen',field.y+field.height<=450,field);ok('phone: and is on its line',/the note "low" beside .*line 25$/.test((await h.titles()).at(-1)),await h.titles());
 await t.ctx.close();
};
/** Marks on the text of a terminal: they are part of what scrolls. */
const terminal=async()=>{
 const t=await start(L.dir+'/marks-terminal',{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true}),{p}=t,h=hands(p),term='.first .term';
 await p.evaluate(()=>tab.front().print(Array.from({length:90},(_,i)=>`row${i} of some${i===5?' bii':''}\n`).join('')));await h.wait(300);await h.begin();await h.stroke(h.ring(await h.word(term,'row80')));
 const at=await h.word(term,'row84');await h.press('Text');await p.touchscreen.tap(at.x+150,at.y+8);await p.keyboard.type('Bii');await p.keyboard.press('Enter');await h.wait(300);await h.press('Done');
 ok('terminal: marks are where they were drawn',near((await h.seen(term))[0],h.middle(await h.word(term,'row80'))),await h.seen(term));
 // No scroll event has come yet when both are looked at.
 const both=await p.evaluate(()=>{const term=document.querySelector('.first .term'),mark=term.querySelector('[data-mark]'),off=()=>Math.round(term.getBoundingClientRect().top+1000-mark.getBoundingClientRect().top),was=off(),from=term.scrollTop;term.scrollTop-=137;return [off()-was,term.scrollTop-from];});
 ok('terminal: and move with the text at once',both[0]===-137&&both[1]===-137,both);
 const height=()=>p.evaluate(()=>document.querySelector('.first .term').scrollHeight),high=await height();await p.evaluate(()=>document.querySelector('.first .marks .on-text').parentNode.remove());ok('terminal: they add nothing to scroll',await height()===high,[high,await height()]);
 await h.put('marks.svg',(await h.file())+' ');await h.wait(400);ok('terminal: what it prints does not have a note in it',!/Bii/.test(await t.text())&&!/Bii/.test(await p.evaluate(async()=>(await tab.desk.windows()[0].says()).text)));
 const count=()=>p.locator('.find .count').textContent();await p.locator('.window.front .seek').click();await p.locator('.find input').fill('bii');await h.wait(500);ok('terminal: a search begins at the note that is in sight, not at text above',await count()==='2 of 2',await count());await p.keyboard.press('Escape');
 await p.evaluate(()=>{document.querySelector('.first .term').scrollTop=0;});await p.locator('.window.front .seek').click();await p.locator('.find input').fill('bii');await h.wait(500);ok('terminal: and at text that comes before it',await count()==='1 of 2',await count());await p.keyboard.press('Enter');await h.wait(500);
 const found=await p.evaluate(()=>{const term=document.querySelector('.first .term').getBoundingClientRect(),note=[...document.querySelectorAll('.first .marks text')].at(-1).getBoundingClientRect();return [document.querySelector('.find .count').textContent,note.top>term.top&&note.bottom<term.bottom];});ok('terminal: a note is found, and comes in sight',found.join()==='2 of 2,true',found);
 await p.screenshot({path:L.dir+'/marks-found.png'});await p.keyboard.press('Escape');
 await t.type('clear');await t.idle();await h.wait(300);ok('terminal: a clear leaves nothing to scroll',await p.evaluate(()=>{const term=document.querySelector('.first .term');return term.scrollHeight<=term.clientHeight;}));await t.ctx.close();
};
const SEEN={content:`(()=>{const real=visualViewport,to=new EventTarget();let kept=null;self.keyboard=height=>{kept=height?{height,offsetTop:0}:null;to.dispatchEvent(new Event('resize'));};
 for(const name of ['height','offsetTop','scale'])Object.defineProperty(to,name,{get:()=>kept?.[name]??real[name]});Object.defineProperty(self,'visualViewport',{value:to,configurable:true});})()`};
desk().then(phone).then(terminal).catch(error=>{console.log('FAIL',error);process.exit(1);});
