// The tag of a window on a phone: one line above the bar, which opens as a list with Run or Send in each row; and words of a tag on any screen, which go to the chat that the person wrote to last.
const {start}=require('./agent.cjs'),{dir}=require('./lib.cjs'),assert=require('assert');
const UA='Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
(async()=>{
 const t=await start(dir+'/taglist',{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true,userAgent:UA}),{p}=t;
 const shot=n=>p.screenshot({path:`${dir}/taglist-${n}.png`}),line=p.locator('.front > .tags'),list=p.locator('#tags'),rows=()=>list.locator('.to').evaluateAll(all=>all.map(one=>[...one.children].map(part=>part.textContent).join(': '))),shut=()=>p.waitForFunction(()=>!document.querySelector('#tags:popover-open'));
 const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),chats=()=>p.evaluate(()=>tab.desk.windows().filter(w=>w.chat&&!w.terminal).length);
 // With no tag, the bar has a button, and the list begins with the field. Enter keeps it.
 await p.evaluate(()=>document.activeElement.blur());assert.equal(await line.count(),0);await p.locator('.front .tag').tap();const field=list.locator('textarea');assert.equal(await p.evaluate(()=>document.activeElement.closest('#tags')!==null),true,'the keyboard opens in the press');
 await field.fill('echo hi; explain what the shell does here; ✦ ls the files; Settings');await shot('field');await p.keyboard.press('Enter');await shut();await line.waitFor();assert.equal(await line.innerText().then(text=>text.replace(/\n/g,' | ')),'echo hi | ✦ explain what the shell does here | ✦ ls the files | Settings');
 // It is one line right above the bar, and the button is gone from the bar.
 const [box,bar]=[await line.boundingBox(),await p.locator('.front > header').boundingBox()];assert(box.height<=42,JSON.stringify(box));assert.equal(Math.round(box.y+box.height),Math.round(bar.y));assert.equal(await p.locator('.front .tag').isVisible(),false);await shot('line');
 // A press on it, also on a command there, opens the list and runs nothing.
 const before=await t.text();await p.touchscreen.tap(box.x+30,box.y+20);await list.waitFor();await list.locator('.to').first().tap();assert.equal(await list.isVisible(),true,'a second tap at once is for no row');assert.deepEqual(await rows(),['echo hi: Run','explain what the shell does here: Send','ls the files: Send','Settings: Open']);await p.waitForTimeout(600);await shot('list');assert.equal(await t.text(),before);
 // A row runs what it says, whatever a program made of the tag meanwhile.
 const id=await p.evaluate(()=>tab.desk.windows()[0].id);await file(`/dev/windows/${id}/settings`,'tag echo other\n').catch(()=>{});await list.locator('.to').first().tap();await shut();await p.waitForTimeout(500);await t.idle();assert.match(await t.text(),/\$ echo hi\s+hi/);
 await p.evaluate(()=>document.activeElement.blur());
 // Words go to the chat that was written to last, with what is lit, which the list shows and the person may leave out.
 await p.evaluate(()=>{tab.open('chat')});await p.waitForSelector('.front .told');await p.waitForTimeout(800);
 await t.tells('first words');await p.waitForFunction(()=>/first words/.test(document.querySelector('.front .told')?.innerText));await p.waitForTimeout(1000);
 await file('notes.txt','one line\n\nanother line\n');await file('.config/cosmic/settings','*.txt: tag make this shorter for me; wc -l $file\n');
 await p.evaluate(()=>{tab.edit('notes.txt')});await p.waitForFunction(()=>document.querySelector('.front h2').textContent==='notes.txt');await line.waitFor();
 await p.evaluate(()=>document.activeElement.blur());await p.waitForTimeout(500);await line.tap();await list.waitFor();assert.deepEqual(await rows(),['make this shorter for me: Send','wc -l notes.txt: Run']);assert.match(await list.locator('.who').innerText(),/^.*Chat.* gets what you send\.$/);await p.waitForTimeout(600);await shot('words');assert.equal(await list.locator('.about').isVisible(),false);
 await list.locator('.to').first().tap();await shut();await p.waitForFunction(()=>/make this shorter for me\s+\(From the tag of window \w{4}, “notes\.txt”\.\)/.test(document.querySelector('.front .told')?.innerText));await p.waitForTimeout(1000);
 // What is lit goes with them, and the list shows it. The person may leave it out.
 await file('.config/cosmic/settings','*.md: tag make this shorter for me\n');await file('long.md','# Title\n\nThe first part.\n\nThe second part.\n');
 const lit=async()=>{await p.evaluate(()=>{const w=tab.desk.windows().find(w=>w.path==='long.md');if(w)tab.desk.front(w);else tab.desk.view('long.md');});await p.waitForFunction(()=>document.querySelector('.front h2').textContent==='long.md');await line.waitFor();await p.locator('.front').getByText('The first part.').tap();await p.waitForTimeout(400);await line.tap();await list.locator('.about').waitFor();assert.match(await list.locator('.about').innerText(),/The first part\./);};
 await lit();await p.waitForTimeout(600);await shot('about');await list.locator('.to').first().tap();await shut();await p.waitForFunction(()=>/The first part/.test(document.querySelector('.front .told')?.innerText));await p.waitForTimeout(1000);
 await lit();await list.getByRole('button',{name:'Leave the selected text out'}).tap();await p.waitForTimeout(500);await list.locator('.to').first().tap();await shut();await p.waitForFunction(()=>/tag of window \w{4}, “long\.md”/.test(document.querySelector('.front .told')?.innerText));assert.equal(await chats(),1);
 // On a wide screen the buttons of the row do the same, with no list. A star stands before words.
 await p.evaluate(()=>document.activeElement.blur());await p.setViewportSize({width:1200,height:812});await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.path==='long.md')));await p.waitForFunction(()=>tab.lit());await p.waitForTimeout(900);await p.locator('.front').getByText('The second part.').tap();await p.waitForTimeout(400);await line.getByRole('button',{name:'✦ make this shorter for me'}).tap();await p.waitForFunction(()=>/The second part/.test(document.querySelector('.told')?.innerText));assert.equal(await list.isVisible(),false);
 // What is lit in the window in front does not go with words of another window.
 await file('notes.txt','one line\n');await file('.config/cosmic/settings','*.txt: tag tell me about this file please\n*.md: tag make this shorter for me\n');await p.evaluate(()=>{const all=tab.desk.windows(),by=path=>all.find(w=>w.path===path);by('notes.txt').node.style.cssText+='left:700px;top:20px;width:400px;height:300px';tab.desk.front(by('long.md'));});await p.waitForFunction(()=>tab.lit());await p.waitForTimeout(900);
 await p.getByRole('button',{name:'✦ tell me about this file please'}).dispatchEvent('click');await p.waitForFunction(()=>/tell me about this file please\s+\(From the tag of window \w{4}, “notes\.txt”\.\)/.test(document.querySelector('.told')?.innerText));
 // The menu of the desktop has words too.
 await file('.config/cosmic/settings','desktop: tag what changed here today?\n');await p.evaluate(async()=>{for(const w of tab.desk.windows())if(w.path)w.shut();});await p.waitForTimeout(500);
 await p.mouse.click(1150,780);await p.locator('#menu').getByText('✦ what changed here today?').click();await p.waitForFunction(()=>/what changed here today\?/.test(document.querySelector('.told')?.innerText));assert.equal(await chats(),1);
 await t.ctx.close();console.log('ok');process.exit();
})().catch(error=>{console.log(error);process.exit(1);});
