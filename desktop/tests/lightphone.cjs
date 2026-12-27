// What can be done with what is lit, on a phone: it stands at the foot of the window, also where the person has pressed nothing.
const {start}=require('./agent.cjs'),{dir}=require('./lib.cjs'),assert=require('assert');
const UA='Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
(async()=>{
 const t=await start(dir+'/lightphone',{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true,userAgent:UA}),{p}=t;
 const row=p.locator('#selected'),lit=()=>p.evaluate(()=>tab.lit()?.words??''),box=what=>p.locator(what).boundingBox(),roll=by=>p.evaluate(by=>{document.querySelector('.front .app').scrollTop+=by;},by),shot=n=>p.screenshot({path:`${dir}/lightphone-${n}.png`});
 await p.evaluate(async text=>{document.activeElement.blur();await tab.kernel.write('foo.md',new TextEncoder().encode(text));tab.desk.view('foo.md');},'# foo bar\n\n`foo.md` is a file.\n\nBaz. Spam eggs of `foo.md`\n\n'+Array.from({length:60},(_,i)=>`Part ${i}.`).join('\n\n')+'\n');
 // A text that was opened, and not pressed: the first line is lit, and the buttons stand right above the bar.
 await p.waitForFunction(()=>tab.lit()?.words==='foo bar');await row.waitFor();const comment=row.getByRole('button',{name:'Comment'});assert(await comment.isVisible());assert.equal(await p.locator('#run').isVisible(),false,'a title is no command');let [at,bar]=[await box('#selected'),await box('.front > header')];assert.equal(Math.round(at.y+at.height),Math.round(bar.y));await shot('view');
 // A scroll moves the light, and Comment is on what is lit then.
 await roll(700);await p.waitForFunction(()=>/^Part/.test(tab.lit()?.words));await p.waitForTimeout(500);const now=await lit();await comment.tap();assert.equal(await p.innerText('#remark p'),now);await p.getByRole('button',{name:'Drop this remark'}).tap();
 // Nor is Run there for prose that begins with code.
 await roll(-1e5);await p.waitForTimeout(400);await p.locator('.front').getByText('is a file').tap();await p.waitForFunction(()=>tab.lit()?.words==='foo.md is a file.');await p.waitForTimeout(500);assert.equal(await p.locator('#run').isVisible(),false);
 // The last line comes clear of the buttons.
 await roll(1e5);await p.waitForFunction(()=>tab.lit()?.words==='Part 59.');await p.waitForTimeout(500);at=await box('#selected');const last=await p.evaluate(()=>tab.lit().range.getBoundingClientRect().bottom);assert(last<=at.y,`${last} ${at.y}`);
 // Code within a line is as large as the line.
 assert.deepEqual(await p.evaluate(()=>{const code=document.querySelector('.front .page p code');return [getComputedStyle(code).fontSize===getComputedStyle(code.closest('p')).fontSize];}),[true]);
 // In a chat that is scrolled back they stand above the message field.
 t.play.reply=Array.from({length:60},(_,i)=>`Line ${i} of \`foo.md\``).join('\n\n');await p.evaluate(()=>{tab.open('chat')});await p.waitForSelector('.front .message textarea');await p.fill('.front .message textarea','tell me');await p.locator('.front .message .main').tap();await p.waitForFunction(()=>/Line 59/.test(document.querySelector('.front .told').innerText)&&document.querySelector('.front > header > .stop').hidden);await p.evaluate(()=>document.activeElement.blur());
 // Nothing is lit at the end.
 await p.waitForFunction(()=>{const all=document.querySelector('.front .app');return all.scrollHeight-all.scrollTop-all.clientHeight<2&&!tab.lit()&&document.querySelector('#selected').hidden;});await roll(-900);await row.waitFor();assert.match(await lit(),/^Line \d+ of foo\.md$/);at=await box('#selected');const say=await box('.front .message');assert.equal(Math.round(at.y+at.height),Math.round(say.y));await shot('chat');
 // Its bar keeps clear of the microphone.
 const [close,speak]=[await box('.front .close'),await box('#speak')];assert(close.x+close.width+8<=speak.x,JSON.stringify([close,speak]));
 // In the field, only a press or a selection has buttons, which would cover it.
 await p.locator('.front .message textarea').tap();await p.evaluate(()=>{document.body.classList.add('typing');dispatchEvent(new Event('resize'));document.body.classList.add('typing');});await p.waitForFunction(()=>document.querySelector('#selected').hidden);await p.evaluate(()=>{document.activeElement.blur();dispatchEvent(new Event('resize'));});await row.waitFor();
 await roll(-1e5);await p.waitForFunction(()=>/tell me/.test(tab.lit()?.words));await p.waitForTimeout(400);await shot('quote');
 await t.ctx.close();console.log('ok');process.exit();
})().catch(error=>{console.log(error);process.exit(1);});
