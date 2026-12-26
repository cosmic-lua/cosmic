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
 const field=p.locator('#said textarea'),send=p.locator('#said .main'),mine=()=>p.locator('.mine, .told .page > blockquote:has(> :not(blockquote))').allInnerTexts(),log=()=>p.evaluate(()=>live.log.join()),shut=async()=>{await p.waitForFunction(()=>!document.querySelector('#said:popover-open'));};
 // The words come while they are said, and go nowhere by themselves.
 await p.locator('#speak').tap();assert.equal(await log(),'start');await p.evaluate(()=>live.says('Make the'));assert.equal(await field.inputValue(),'Make the');
 await p.evaluate(()=>live.says('Make the stars blue',' and add a moon'));assert.equal(await field.inputValue(),'Make the stars blue and add a moon');assert.equal(await p.evaluate(()=>document.activeElement.localName),'button','no keyboard');
 await p.screenshot({path:require('./lib.cjs').dir+'/speak.png'});
 // Who corrects them is not written over.
 await field.fill('Make the stars red');await p.evaluate(()=>live.says('Make the stars blue and more'));assert.equal(await field.inputValue(),'Make the stars red');assert.equal(await log(),'start,abort');assert.deepEqual(await mine(),[]);
 // They go to the agent of the terminal, also where the shell would run them; what is typed there stays.
 await p.evaluate(()=>{document.querySelector('.front .live .entry').value='draft'});await field.fill('ls the files');await send.tap();await shut();
 await p.waitForFunction(()=>/✦ ls the files/.test(document.querySelector('.term').innerText));assert.equal(await p.inputValue('.front .live .entry'),'draft');await p.waitForFunction(()=>/done/.test(document.querySelector('.term .theirs')?.innerText));
 await p.fill('.front .live .entry','');await p.evaluate(()=>document.activeElement.blur());
 // A chat in front gets them, though the browser never tells of the end.
 await t.type('open chat');await p.waitForSelector('.front .say textarea');await p.waitForTimeout(1000);await p.evaluate(()=>{self.deaf=true;document.activeElement.blur()});
 await p.locator('#speak').tap();await p.evaluate(()=>live.says('hello there'));await send.tap();await shut();await p.waitForFunction(()=>[...document.querySelectorAll('.front .told .page > blockquote:has(> :not(blockquote))')].some(node=>node.textContent.trim()==='hello there'));
 // One that is cancelled is over.
 await p.locator('#speak').tap();await p.evaluate(()=>live.says('never mind'));await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();assert.match(await log(),/abort/);await p.evaluate(()=>live.says('never mind this'));
 await p.locator('#speak').tap();assert.equal(await field.inputValue(),'');
 // Words of one that was cancelled are not sent by the next press, though the first Send waits for them still.
 const count=await p.locator('.front .told .page > blockquote:has(> :not(blockquote))').count();
 await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();await p.locator('#speak').tap();await p.evaluate(()=>live.says('the first'));
 await p.evaluate(()=>{document.querySelector('#said .main').click();document.querySelector('#said .do button').click();document.querySelector('#speak').click()});await p.evaluate(()=>live.says('half of the'));await p.waitForTimeout(2000);
 assert.equal(await field.inputValue(),'half of the');assert.equal(await p.locator('.front .told .page > blockquote:has(> :not(blockquote))').count(),count);
 // Another fault is told, and Apple still hears the next: the sound goes to no other company for it.
 assert.match(await p.innerText('#said .who'),/^Apple writes/);await p.evaluate(()=>{live.onerror({error:'network'});live.onend()});assert.match(await p.innerText('#said .bad'),/network/);assert.equal(await field.inputValue(),'half of the');assert.equal(await p.locator('#said .ear.on').count(),0);
 // Another window takes no keyboard from who corrects the words there.
 await field.fill('mine');await field.focus();await p.evaluate(()=>{document.body.classList.add('typing');tab.open('files');});await p.waitForFunction(()=>document.querySelector('.front h2').textContent==='Files');assert.equal(await p.evaluate(()=>!!document.activeElement.closest('#said')),true);await p.evaluate(()=>{document.body.classList.remove('typing');[...document.querySelectorAll('.window.front .close')].at(-1).click()});
 // A chat that cannot take the words now keeps them.
 await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();await p.evaluate(()=>{tab.open('chat')});await p.waitForSelector('.front .say textarea');await p.evaluate(()=>{document.activeElement.blur();tab.desk.windows().find(w=>w.chat).chat.stopped=true});
 await p.locator('#speak').tap();await p.evaluate(()=>live.says('kept for later'));await send.tap();await shut();await p.waitForFunction(()=>document.querySelector('.front .say textarea').value==='kept for later');assert.equal(await p.locator('.front .told .page > blockquote:has(> :not(blockquote))').count(),count);
 await p.evaluate(()=>{tab.desk.windows().find(w=>w.chat).chat.stopped=false});await p.fill('.front .say textarea','');
 // Send ends what the microphone of the chat hears.
 await p.locator('.front .say .ear').tap();await p.evaluate(()=>{live.says('from the chat');document.activeElement.blur()});await p.locator('.front .say .main').tap();await p.waitForFunction(()=>[...document.querySelectorAll('.front .told .page > blockquote:has(> :not(blockquote))')].some(node=>node.textContent.trim()==='from the chat'));assert.match(await log(),/stop,abort/);assert.equal(await p.locator('.front .say .ear.on').count(),0);
 // A tap beside the sheet closes it, and what was said stands there the next time.
 await p.locator('#speak').tap();await p.evaluate(()=>live.says('not sent yet'));await p.touchscreen.tap(200,60);await shut();await p.locator('#speak').tap();assert.equal(await field.inputValue(),'not sent yet');await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();
 // No style makes the button larger, or hides the sheet.
 await p.evaluate(()=>tab.kernel.write('desktop.css',new TextEncoder().encode(':root { --paper: rgb(1, 2, 3) } button { min-height: 300px; min-width: 300px } #speak { zoom: 4; min-height: 80vh !important } #speak::before { content: ""; position: fixed; inset: 40% 0 20% 0 } #said { opacity: 0 } #said .main::before { content: ""; position: fixed; inset: 0 }')));await p.waitForFunction(()=>getComputedStyle(document.documentElement).getPropertyValue('--paper')==='rgb(1, 2, 3)');
 assert(!await p.evaluate(()=>document.elementFromPoint(200,400).closest('#speak')));await p.locator('#speak').tap();assert.deepEqual(await p.evaluate(()=>[getComputedStyle(document.querySelector('#said')).opacity,!!document.elementFromPoint(200,60).closest('.main')]),['1',false]);
 await p.evaluate(()=>tab.kernel.remove('desktop.css'));
 // What is selected goes along, with its place, to the chat that was written to last; without it when the person takes it out.
 await p.evaluate(()=>tab.kernel.write('birds.txt',new TextEncoder().encode('one\nthe heron\n')));await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();
 const picks=async()=>{await p.evaluate(()=>tab.desk.view('birds.txt'));await p.waitForSelector('.front pre.text');await p.evaluate(()=>{const walk=document.createTreeWalker(document.querySelector('.front pre.text'),NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf('heron');if(at>=0){getSelection().setBaseAndExtent(walk.currentNode,at,walk.currentNode,at+5);return;}}throw new Error('no heron');});};
 const last=()=>p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal).chat.mine);
 await picks();await p.locator('#speak').tap();await p.waitForFunction(()=>document.querySelector('#said .about span').textContent==='heron');await field.fill('what is this');await p.screenshot({path:require('./lib.cjs').dir+'/speak-about.png'});await send.tap();await shut();
 await p.waitForFunction(()=>/what is this/.test(tab.desk.windows().find(w=>w.chat&&!w.terminal)?.chat.mine));assert.equal(await last(),'> heron\n("birds.txt", line 2)\n\nwhat is this');assert.equal(await p.evaluate(()=>!!document.querySelector('.front .say')),true);
 // One that is left out does not go, and one of a sheet that was closed with no words is gone the next time.
 await p.evaluate(()=>{self.deaf=false;});const quote=p.locator('#said .about'),open=async want=>{await p.locator('#speak').tap();await p.waitForTimeout(300);assert.equal(await quote.isVisible(),want);},beside=async()=>{await p.touchscreen.tap(200,60);await shut();};
 await p.waitForFunction(()=>!tab.desk.windows().find(w=>w.chat&&!w.terminal).chat.busy);await picks();await open(true);assert.match(await p.innerText('#said .who'),/Chat.* gets it when you send it/);
 await p.locator('#said').getByRole('button',{name:'Leave the selected text out'}).tap();await field.fill('only words');await send.tap();await shut();await p.waitForFunction(()=>/only words/.test(tab.desk.windows().find(w=>w.chat&&!w.terminal).chat.mine));assert.equal(await last(),'only words');
 await picks();await open(true);await beside();await p.evaluate(()=>getSelection().removeAllRanges());await open(true);assert.equal(await p.innerText('#said .about span'),'one the heron','what is lit');await beside();
 // At the end of a chat nothing is lit.
 await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.chat&&!w.terminal)));await p.waitForTimeout(200);await open(false);await field.fill('kept');await beside();
 // Words that were kept are not about what is selected later. The press itself may drop the selection.
 await picks();await open(false);await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();
 await picks();await p.evaluate(()=>document.querySelector('#speak').addEventListener('pointerup',()=>getSelection().removeAllRanges(),{once:true}));await open(true);
 await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();
 // What is selected in the frame of a page goes along too, and is gone with the page.
 await p.evaluate(()=>tab.kernel.write('page.html',new TextEncoder().encode('<p>framed words</p>')));await p.evaluate(()=>tab.desk.view('page.html'));await p.waitForSelector('.front iframe');
 const inside=async()=>{for(const one of p.frames())if(await one.evaluate(()=>/framed words/.test(document.body?.innerText??'')&&!document.querySelector('iframe')).catch(()=>false))return one;await p.waitForTimeout(100);return inside();},frame=await inside();
 await p.locator('.front iframe').last().focus();await frame.evaluate(()=>getSelection().selectAllChildren(document.querySelector('p')));await p.waitForSelector('#comment:visible');
 await open(true);assert.equal(await p.innerText('#said .about span'),'framed words');await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();
 await p.evaluate(()=>document.querySelector('.front iframe').remove());await open(false);await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();
 // What a terminal shows goes to its own agent, at the prompt.
 await p.evaluate(()=>{tab.open('terminal');const w=tab.desk.windows().find(w=>w.terminal&&!w.agent);document.activeElement.blur();const walk=document.createTreeWalker(w.node.querySelector('.term'),NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf('ls the files');if(at>=0){getSelection().setBaseAndExtent(walk.currentNode,at,walk.currentNode,at+2);return;}}});
 await open(true);assert.match(await p.innerText('#said .who'),/Terminal.* gets it/);await field.fill('say more');
 // It goes to nobody whose name was not shown: a terminal that is busy at the Send gets it at the next one.
 await p.evaluate(()=>{const {terminal}=tab.desk.windows().find(w=>w.terminal&&!w.agent);terminal.queue.push('x');});await send.tap();await p.waitForFunction(()=>/This goes to .*Chat.* now/.test(document.querySelector('#said .bad').textContent));await p.evaluate(()=>{tab.desk.windows().find(w=>w.terminal&&!w.agent).terminal.queue.length=0;});await send.tap();await p.waitForFunction(()=>/This goes to .*Terminal.* now/.test(document.querySelector('#said .bad').textContent));await send.tap();await shut();await p.waitForFunction(()=>/✦ “ls” say more/.test(document.querySelector('.term').textContent));
 await p.evaluate(()=>{getSelection().removeAllRanges();tab.open('chat');});await p.waitForSelector('.front .say textarea');await p.evaluate(()=>document.activeElement.blur());await p.locator('#speak').tap();
 // One that refuses: the sound is recorded, and Send waits for its words.
 await p.evaluate(()=>{live.onerror({error:'service-not-allowed'});live.onend()});await p.waitForSelector('#said .ear.on');assert.match(await p.innerText('#said .who'),/^OpenRouter/);await p.waitForTimeout(600);await send.tap();await shut();
 await p.waitForFunction(()=>[...document.querySelectorAll('.front .told .page > blockquote:has(> :not(blockquote))')].some(node=>node.textContent.trim()==='Draw a clock.'));assert.equal(asked,1);
 // From then on it is not asked again.
 await p.evaluate(()=>{live.log=[]});await p.locator('#speak').tap();await p.waitForSelector('#said .ear.on');assert.equal(await log(),'');await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await p.waitForTimeout(400);assert.equal(asked,1,'what is cancelled goes to nobody');
 // A sheet that is closed otherwise than by Cancel keeps what was recorded too.
 await p.locator('#speak').tap();await p.waitForSelector('#said .ear.on');await p.waitForTimeout(600);await p.touchscreen.tap(200,60);await shut();await p.waitForFunction(()=>document.querySelector('#said textarea').value==='Draw a clock.');assert.equal(await p.evaluate(()=>document.querySelector('#said .ear').classList.contains('on')),false);
 await p.locator('#speak').tap();assert.equal(await field.inputValue(),'Draw a clock.');await p.locator('#said').getByRole('button',{name:'Cancel'}).tap();await shut();
 // Words that do not come keep the sheet, and nothing is sent.
 const sent=await p.locator('.front .told .page > blockquote:has(> :not(blockquote))').count();await ctx.route(/audio\/transcriptions/,r=>r.request().method()==='OPTIONS'?r.fulfill({status:204,headers:cors}):r.fulfill({status:402,headers:{...cors,'content-type':'application/json'},body:JSON.stringify({error:{message:'Insufficient credits'}})}));
 await p.locator('#speak').tap();await p.waitForSelector('#said .ear.on');await field.fill('half');await p.waitForTimeout(600);await send.tap();await p.waitForFunction(()=>/Insufficient credits/.test(document.querySelector('#said .bad').textContent));assert(await p.locator('#said').isVisible());assert.equal(await field.inputValue(),'half');assert.equal(await p.locator('.front .told .page > blockquote:has(> :not(blockquote))').count(),sent);
 console.log('speak ok');await ctx.close();
})().catch(e=>{console.log(e);process.exit(1);});
