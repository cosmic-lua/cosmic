// The person's own rules of what a text opens, in open.tl. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/open'),{p}=t;
 const until=async(does,want)=>{let got;for(let i=0;i<150;i++){got=await does().catch(error=>error.message);if(want instanceof RegExp?want.test(got):got===want)return;await p.waitForTimeout(100);}assert.fail(`${JSON.stringify(got)} is not ${want}`);};
 const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
 const rules=text=>file('open.tl',`local Open = require("cosmic.open")\nOpen.run({\n${text}\n})\n`),log=()=>p.evaluate(()=>tab.desk.windows().find(w=>w.key==='log')?.node.innerText??'');
 const typed=()=>p.locator('.live input').first().inputValue(),meant=what=>p.evaluate(async what=>{const got=await tab.cosmic('meant',{text:what,at:'~',home:true});return got.kind?`${got.kind} ${got.to}`:'none';},what);
 /** Clicks the last `word` of the terminal, with Ctrl. */
 const click=async word=>{const at=await p.evaluate(word=>{let found;for(const walk=document.createTreeWalker(document.querySelector('.term'),4);walk.nextNode();){const {currentNode:node}=walk,i=node.data.lastIndexOf(word);if(i>=0&&!node.parentElement.closest('.live')){const range=document.createRange();range.setStart(node,i);range.setEnd(node,i+word.length);const box=range.getBoundingClientRect();found={x:box.x+box.width/2,y:box.y+box.height/2};}}return found;},word);assert(at,word);await p.keyboard.down('Control');await p.mouse.click(at.x,at.y);await p.keyboard.up('Control');};
 await file('notes/a.md','# A\n');assert.equal(await meant('note:a'),'none');
 await rules(String.raw`{ match = [[note:(\w+)]], file = "notes/$1.md" },
{ match = [[#(\d+)]], site = "https://a.example/$1" },
{ match = [[^grep (.+)$]], command = "grep -rn $1 ." },
{ match = [[ask: (.+)]], comment = "Look into $1" },`);
 await until(()=>meant('note:a'),'file notes/a.md');assert.equal(await meant('note:b'),'none');
 // `open` goes by them.
 await t.type('open note:a');await until(()=>p.evaluate(()=>tab.desk.windows().some(w=>w.key==='notes/a.md'||w.path==='notes/a.md'||/notes\/a/.test(w.heading()))+''),'true');
 await t.type("open 'grep x'");await until(t.text,/a rule of open\.tl makes this line of it: grep -rn x \./);
 // A site asks as any other.
 await t.type("echo 'see #12'; echo 'grep it is'; echo 'ask: the heron'");await t.idle();
 await click('#12');await p.waitForSelector('#ask .no');assert.match(await p.locator('#ask').innerText(),/https:\/\/a\.example\/12/);await p.click('#ask .no');
 // A line stands at the prompt, and nothing ran.
 await click('grep it is');await until(typed,"grep -rn 'it is' .");await p.waitForTimeout(300);assert.equal(await typed(),"grep -rn 'it is' .");await p.locator('.live input').first().fill('');
 // Words go to the agent, with the line.
 await click('the heron');await until(()=>p.locator('.talk .mine').last().innerText(),/> ask: the heron[\s\S]*Look into the heron/);
 // What an agent opens by a rule is a file or a site, no line.
 const said=await p.evaluate(async()=>{const agent=tab.kernel.hand();try{return await agent.act('open',{what:'grep x'});}catch(error){return error.message;}finally{agent.end();}});assert.match(said,/makes this command of it: grep -rn x \./);
 // A fault is told in the log, and the rules of before stay.
 await rules('{ match = [[(]], file = "x" },');await t.type('open log');await until(log,/open\.tl: .*rule 1, \(/);assert.equal(await meant('note:a'),'file notes/a.md');
 // A change counts at once, and without the file there are no rules.
 await rules('{ match = [[note:a]], site = "https://b.example/" },');await until(()=>meant('note:a'),'site https://b.example/');
 await t.type('rm open.tl');await until(()=>meant('note:a'),'none');
 console.log('open ok');await t.ctx.close();
})().catch(e=>{console.log(e);process.exit(1);});
