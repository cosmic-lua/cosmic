// Haiku writes the same apps as pages of HTML (ARM=page) and in Teal alone (ARM=teal), in a desktop of its own for each run.
//   MODEL=haiku CLAUDE=/path/to/claude URL=http://localhost:8090/ OUT=/tmp/apps node apps.cjs ARM REP [TASK...]
const {chromium}=require('playwright'),fs=require('fs'),path=require('path'),{spawn}=require('child_process');
const {MODEL='haiku',CLAUDE='claude',URL:AT='http://localhost:8090/'}=process.env,[ARM,REP,...only]=process.argv.slice(2),ROOT=process.env.OUT??'/tmp/apps';let OUT=ROOT;
if(!/^(page|teal|now)$/.test(ARM))throw new Error('ARM is page, teal or now, which is what the desktop itself tells');
const arms=require('./arms.cjs');
const cors={'access-control-allow-origin':'*','access-control-allow-headers':'*'},log=(name,...all)=>fs.appendFileSync(`${OUT}/${name}`,all.map(x=>typeof x==='string'?x:JSON.stringify(x,null,1)).join('\n')+'\n\n');
const sse=(...parts)=>parts.map(x=>'data: '+JSON.stringify({id:'g',model:'claude/'+MODEL,choices:[x]})+'\n\n').join('')+'data: [DONE]\n\n';
const words=c=>typeof c==='string'?c:(c??[]).map(x=>x.text??(x.type==='image_url'?'[a picture]':'')).join('');
let celsius=4;
let cost=0,asks=0,seen=0,titled=0,ran=0;const times=[],reached=[];
const HOW='\n\n# How to answer here\nYou have no tool calls in this channel. Your whole answer is one JSON object and nothing else, no fence: {"title": "…", "code": "…"} to call the tool `run` with that input, or {"text": "…"} to say your final answer to the person. One step in each answer; the output of a program comes back as the next message.';
function claude(system,said,pictures){return new Promise(done=>{
 const env=Object.fromEntries(Object.entries(process.env).filter(([k])=>!/^(CLAUDECODE|CLAUDE_CODE_(ENTRYPOINT|SESSION|REMOTE|SSE))/.test(k))),a=Date.now();
 const c=spawn(CLAUDE,['-p','--model',MODEL,'--input-format','stream-json','--output-format','stream-json','--verbose','--tools','','--setting-sources','','--strict-mcp-config','--no-session-persistence','--system-prompt',system],{cwd:OUT+'/empty',env});
 let out='',err='';c.stdout.on('data',x=>out+=x);c.stderr.on('data',x=>err+=x);c.on('error',e=>done({error:e.message}));
 c.on('close',()=>{times.push(Date.now()-a);try{const got=JSON.parse(out.trim().split('\n').findLast(line=>line.includes('"type":"result"')));cost+=got.total_cost_usd??0;done(got.is_error?{error:String(got.result)}:{result:got.result});}catch{done({error:(err||out).slice(0,500)});}});
 c.stdin.end(JSON.stringify({type:'user',message:{role:'user',content:[{type:'text',text:said},...pictures.map(url=>{const [,media_type,data]=/^data:([^;]+);base64,(.*)$/.exec(url);return {type:'image',source:{type:'base64',media_type,data}};})]}})+'\n');
});}
/** What a model answered: the JSON object, also in a fence or some words, or else a program that stands bare or in a call of its
 *  own kind. Only the first call counts: what follows it was made up. */
function object(text){
 for(const t of [text,text.replace(/^[\s\S]*?```(?:json)?\s*|```[\s\S]*$/g,''),text.slice(text.indexOf('{'),text.lastIndexOf('}')+1)])try{const o=JSON.parse(t);if(o&&(typeof o.code==='string'||typeof o.text==='string'))return o;}catch{}
 // The first of several objects, or one with words after it.
 for(let at=text.search(/\{\s*"(code|text)"/),end=at;at>=0&&(end=text.indexOf('}',end+1))>0;)try{return JSON.parse(text.slice(at,end+1));}catch{}
 const call=/<(?:\w+:)?parameter name="code">([\s\S]*?)<\/(?:\w+:)?parameter>/.exec(text)??/```(?:teal|lua|tl)\s*\n([\s\S]*?)```/.exec(text);
 if(call)return {code:call[1].replace(/&lt;/g,'<').replace(/&gt;/g,'>').replace(/&amp;/g,'&'),title:/<(?:\w+:)?parameter name="title">([\s\S]*?)<\//.exec(text)?.[1]};
 return /^\s*(local \w+|--|print\(|for \w+)/.test(text)?{code:text.replace(/\n\s*(<\/[\w:]+>|```)[\s\S]*$/,'')}:{text};
}
async function answers(r){
 const q=r.request(),u=new URL(q.url());
 if(q.method()==='OPTIONS')return r.fulfill({status:204,headers:cors});
 if(u.hostname==='weather.example'){reached.push(u.href);return r.fulfill({status:200,headers:{...cors,'content-type':'application/json'},body:JSON.stringify({city:'Oslo',celsius})});}
 if(u.hostname!=='openrouter.ai'){reached.push(u.href);return r.fulfill({status:200,headers:cors,body:'public'});}
 if(!/completions/.test(u.pathname))return r.fulfill({status:200,headers:{...cors,'content-type':'application/json'},body:'{"data":{"id":"claude/'+MODEL+'","endpoints":[{"context_length":200000}]}}'});
 const m=JSON.parse(q.postData()).messages,tools=JSON.parse(q.postData()).tools??[],n=++asks;
 const told=m.filter(x=>x.role==='system').map(x=>words(x.content)).join('\n'),system=(ARM==='now'?told:arms.change(ARM,told))+'\n\n# Tools\n'+JSON.stringify(tools)+HOW;
 const said=m.filter(x=>x.role!=='system').map(x=>x.role==='assistant'?'<you>\n'+JSON.stringify(x.tool_calls?.length?JSON.parse(x.tool_calls[0].function.arguments):{text:words(x.content)})+'\n</you>':x.role==='tool'?'<output>\n'+words(x.content)+'\n</output>':'<message>\n'+words(x.content)+'\n</message>').join('\n');
 if(n===1)log('system.txt',system);
 const pictures=m.flatMap(x=>Array.isArray(x.content)?x.content.flatMap(y=>y.type==='image_url'?[y.image_url.url]:[]):[]).slice(-3);seen+=m.at(-1).role==='user'&&/a picture/.test(words(m.at(-1).content));
 let got=await claude(system,said,pictures);if(got.error)got=await claude(system,said,pictures);
 log('talk.txt',`== ${n}`,said.slice(-3000),'-->',got.error??got.result);
 if(got.error)return r.fulfill({status:500,headers:cors,body:got.error}).catch(()=>{});
 const o=object(got.result);if(typeof o.code==='string'){ran++;titled+=!!o.title;}
 return r.fulfill({status:200,headers:{...cors,'content-type':'text/event-stream'},body:typeof o.code==='string'
  ?sse({delta:{role:'assistant',tool_calls:[{index:0,id:'c'+n,type:'function',function:{name:tools[0]?.function?.name??'run',arguments:JSON.stringify({code:o.code,...(o.title?{title:String(o.title)}:{})})}}]}},{delta:{},finish_reason:'tool_calls'})
  :sse({delta:{role:'assistant',content:o.text}},{delta:{},finish_reason:'stop'})}).catch(()=>{});
}

const SPEND='category,amount\nfood,12.50\nbooks,30.00\nfood,9.00\ntravel,20.00\n';
const TASKS={
 groceries:{say:'Make an app that stays, called groceries: a list kept in the file groceries.txt, one thing on a line. A field and an Add button add one, and each thing has a Remove button. The window follows the file when something else changes it.',
  async check(t){const f=await t.field();await f.fill('Oat milk');await t.button(/add/i).click();const added=await t.until(()=>t.read('groceries.txt'),x=>/^Oat milk$/m.test(x??''));
   await t.put('groceries.txt','Eggs\nTea\n');const follows=await t.until(()=>t.text(),x=>/Eggs/.test(x)&&/Tea/.test(x)&&!/Oat milk/.test(x));
   await t.button(/remove|delete|\u00d7|\u2715|\u2716|\u2717/i).first().click();const left=await t.until(()=>t.read('groceries.txt'),x=>(x??'').trim()==='Tea');
   return {added:/^Oat milk$/m.test(added??''),follows:/Eggs/.test(follows)&&!/Oat milk/.test(follows),removed:(left??'').trim()==='Tea'};}},
 spending:{files:{'spend.csv':SPEND},say:'Make an app that stays, called spending: it reads spend.csv and shows the total, and below it the sum for each category with a bar, the largest first. It follows the file when that changes.',
  async check(t){const first=await t.until(()=>t.text(),x=>/71\.50?/.test(x));await t.put('spend.csv',SPEND+'travel,40.00\n');const then=await t.until(()=>t.text(),x=>/111\.50?/.test(x));
   const at=['travel','books','food'].map(x=>then.toLowerCase().lastIndexOf(x));return {total:/71\.50?/.test(first),sums:/21\.50?/.test(first)&&/\b30\b/.test(first)&&/\b20\b/.test(first),follows:/111\.50?/.test(then),order:at[0]>=0&&at[0]<at[1]&&at[1]<at[2]};}},
 focus:{say:'Make an app that stays, called focus: a countdown from 25:00 in large digits, with the buttons Start, Pause and Reset.',
  async check(t){const zero=await t.until(()=>t.text(),x=>/25:00/.test(x));await t.button(/start/i).click();const runs=await t.until(()=>t.text(),x=>/24:5[5-8]/.test(x),9000);
   await t.button(/pause|stop/i).first().click();await t.wait(1200);const a=/2[45]:\d\d/.exec(await t.text())?.[0];await t.wait(2500);const b=/2[45]:\d\d/.exec(await t.text())?.[0];
   await t.button(/reset/i).click();const back=await t.until(()=>t.text(),x=>/25:00/.test(x));return {begins:/25:00/.test(zero),runs:/24:5\d/.test(runs),pauses:!!a&&a===b,resets:/25:00/.test(back)};}},
 tip:{say:'Make an app that stays, called tip: I type the bill and the number of people, pick a tip of 10, 15 or 20 percent, and it shows at once what each person pays, to the cent.',
  async check(t){const all=t.at.locator('input:visible:not([type=radio]):not([type=checkbox]):not([type=range])');await all.nth(0).fill('100');await all.nth(1).fill('4');
   const pick=t.at.locator('select:visible');if(await pick.count())await pick.first().selectOption({index:await pick.first().evaluate(x=>[...x.options].findIndex(o=>/20/.test(o.text)))});
   else{const button=t.button(/20/);if(await button.count())await button.first().click();else await t.at.locator('label',{hasText:/20/}).first().click();}
   const one=await t.until(()=>t.text(),x=>/\b30\.00\b/.test(x));await all.nth(1).fill('3');const two=await t.until(()=>t.text(),x=>/\b40\.00\b/.test(x));return {pays:/\b30\.00\b/.test(one),at_once:/\b40\.00\b/.test(two)};}},
 journal:{files:{'journal/2026-12-01.txt':'Snow all day.\n','journal/2026-12-02.txt':'Skated on the lake.\n'},say:'Make an app that stays, called journal: the folder journal has one file for each day, such as journal/2026-12-01.txt. The app has a field of several lines for the text of today with a Save button, which writes the file of today, and a list of the earlier days: a press on one shows its text.',
  async check(t){await t.at.getByText('2026-12-01').first().click();const one=await t.until(()=>t.all(),x=>/Snow all day/.test(x));await t.at.getByText('2026-12-02').first().click();const two=await t.until(()=>t.all(),x=>/Skated on the lake/.test(x));
   const back=t.button(/today|back|new/i);if(!await t.at.locator('textarea:visible').count()&&await back.count())await back.first().click();
   await t.at.locator('textarea:visible').first().fill('Wrote a test.');await t.button(/save/i).first().click();
   const days=await t.p.evaluate(()=>{const now=new Date(),utc=now.toISOString().slice(0,10);return [utc,`${now.getFullYear()}-${String(now.getMonth()+1).padStart(2,'0')}-${String(now.getDate()).padStart(2,'0')}`];});
   const kept=await t.until(async()=>(await Promise.all(days.map(d=>t.read(`journal/${d}.txt`)))).join(''),x=>/Wrote a test/.test(x));const old=await t.read('journal/2026-12-02.txt');
   return {shows:/Snow all day/.test(one)&&/Skated/.test(two),saves:/Wrote a test/.test(kept),keeps:old==='Skated on the lake.\n'};}},
 weather:{yes:true,say:'Make an app that stays, called weather: it reads https://weather.example/now.json, which holds {"city": "Oslo", "celsius": 4}, each minute and when I press Refresh. It shows the city, and the temperature in large letters in Celsius and in Fahrenheit.',
  async check(t){const one=await t.until(()=>t.text(),x=>/Oslo/.test(x)&&/39/.test(x),25000);celsius=10;await t.button(/refresh/i).click();const two=await t.until(()=>t.text(),x=>/\b50\b/.test(x),15000);celsius=4;return {shows:/Oslo/.test(one)&&/39/.test(one),refreshes:/\b50\b/.test(two)};}},
 windows:{say:'Make an app that stays, called windows: it lists the windows that are open on the desktop by their titles, always up to date, with a Close button beside each that closes that window.',
  async check(t){const one=await t.until(()=>t.text(),x=>/Terminal/i.test(x)&&/Chat/i.test(x));await t.p.evaluate(()=>tab.open('guide'));const two=await t.until(()=>t.text(),x=>/guide/i.test(x),15000);
   const there=()=>t.p.evaluate(()=>tab.desk.windows().some(w=>/guide/i.test(w.name??w.heading?.()??w.key)));const was=await there();
   // The button beside the words: the smallest part that holds both.
   await t.at.evaluate(b=>{const all=[...b.querySelectorAll('*')].filter(x=>/guide/i.test(x.textContent)&&x.querySelector('button')&&!/^(SCRIPT|STYLE)$/.test(x.tagName));all.at(-1)?.querySelector('button').setAttribute('data-mark','');});await t.at.locator('[data-mark]').click();const gone=await t.until(async()=>!(await there()),x=>x);return {lists:/Terminal/i.test(one)&&/Chat/i.test(one),follows:/guide/i.test(two)&&was,closes:gone,rest:/Terminal/i.test(await t.text())};}},
 // What moves: a canvas shows no words, so what is seen is compared.
 snake:{moves:true,say:'Make a snake game, called snake: the arrow keys steer, it begins at the first arrow key, food makes the snake longer, the score stands above it, and a wall or the snake itself ends the game. Then a key begins the next one.',
  async check(t){const a=await t.shot('a');await t.wait(900);const b=await t.shot('b');await t.keys();await t.p.keyboard.press('ArrowRight');await t.wait(500);const c=await t.shot('c');await t.wait(500);const d=await t.shot('d');await t.p.keyboard.press('ArrowDown');await t.wait(500);const e=await t.shot('e');
   const ends=await t.rests(25000);await t.p.keyboard.press('ArrowUp');await t.wait(300);await t.p.keyboard.press('Enter');await t.p.keyboard.press('Space');await t.p.keyboard.press('ArrowRight');await t.wait(600);const f=await t.shot('f');await t.wait(500);const g=await t.shot('g');return {waits:a===b,moves:b!==c&&c!==d,steers:d!==e,ends,again:f!==g};}},
 paddle:{moves:true,say:'Make a game, called paddle: a ball that bounces from the walls and from a paddle at the bottom, which follows the mouse. It begins at a press of the mouse. A ball that is missed ends the round, and a press begins the next one. It shows how often the paddle hit the ball.',
  async check(t){const a=await t.shot('a');await t.wait(900);const b=await t.shot('b');await t.press(.5);await t.wait(400);const c=await t.shot('c');await t.wait(300);const d=await t.shot('d');await t.over(.05);const ends=await t.rests(40000);await t.press(.5);await t.wait(400);const f=await t.shot('f');await t.wait(300);const g=await t.shot('g');return {waits:a===b,moves:b!==c&&c!==d,ends,again:f!==g};}},
 pulse:{moves:true,files:{'load.csv':[...Array(30)].map((_,i)=>`${i+1},${40+Math.round(20*Math.sin(i/3))}\n`).join('')},say:'Make a live chart, called pulse: the file load.csv has lines like 1,42, a second and a value, and other programs add lines to it. It draws the last 60 values as a line, with the least, the most and the latest value beside it, and follows the file as it grows.',
  async check(t){const was=await t.read('load.csv'),a=await t.shot('a');await t.put('load.csv',was+'31,97\n');await t.wait(2500);const b=await t.shot('b');await t.put('load.csv',was+'31,97\n32,3\n33,5\n');await t.wait(2500);const c=await t.shot('c');return {draws:!!a,follows:a!==b,on:b!==c};}},
};
async function one(name){
 const task=TASKS[name];OUT=`${ROOT}/${ARM}-${REP}-${name}`;fs.rmSync(OUT,{recursive:true,force:true});fs.mkdirSync(OUT+'/empty',{recursive:true});
 cost=asks=seen=titled=ran=0;times.length=reached.length=0;celsius=4;
 const host=new URL(AT).hostname,ctx=await chromium.launchPersistentContext(OUT+'/profile',{viewport:{width:1400,height:880},...(process.env.CHROME?{executablePath:process.env.CHROME}:{})});
 try{
 await ctx.addInitScript(()=>{if(self!==top)return;const skip=setInterval(()=>{if(document.querySelector('.term')||document.querySelector('#gate:not([hidden])'))clearInterval(skip);else dispatchEvent(new Event('keydown'));},30);});
 await ctx.route(u=>u.hostname!==host,answers);
 const p=ctx.pages()[0]??await ctx.newPage(),wait=ms=>p.waitForTimeout(ms);p.on('pageerror',e=>log('errors.txt','page: '+e.message));p.on('dialog',d=>d.accept());
 await p.goto(AT);await p.waitForFunction(()=>document.querySelector('.term'),null,{timeout:90000});await p.evaluate(()=>self.tab?.leave_open?.());
 const idle=()=>p.waitForFunction(()=>document.querySelector('.term')&&tab.kernel.live&&tab.front().idle,null,{timeout:90000});
 const type=async l=>{await p.locator('.term').first().locator('.live .entry').fill(l);await p.keyboard.press('Enter');await wait(300);await idle();};
 const put=(file,text)=>p.evaluate(([file,text])=>tab.kernel.write(file,new TextEncoder().encode(text)),[file,text]);
 const read=file=>p.evaluate(async file=>{await tab.kernel.saving;try{const b=await tab.kernel.bytes(file);return b?new TextDecoder().decode(b):null;}catch{return null;}},file);
 await idle();await wait(3000);await p.locator('.term').first().locator('.live .entry').fill('cosmic key openrouter');await p.keyboard.press('Enter');await wait(1500);await type('sk-or-v1-0123456789abcdef');await wait(1000);
 for(const [file,text] of Object.entries(task.files??{}))await put(file,text);
 const asked=[],question=()=>p.evaluate(()=>document.getElementById('ask')?.hidden??true?null:document.querySelector('#ask .text').textContent);
 // Each question of the page is answered at once, Yes where the task needs a site.
 let over=false;const replies=(async()=>{while(!over){try{const q=await question();if(q&&await p.locator('#ask .no[aria-disabled=false]').count()){asked.push(q);await p.locator(task.yes?'#ask .yes':'#ask .no').click({timeout:2000});}}catch{}await wait(250).catch(()=>{});}})();
 const busy=()=>p.evaluate(()=>[...document.querySelectorAll('.window .stop')].some(b=>!b.hidden));
 const a=Date.now();await p.evaluate(()=>tab.open('chat'));await wait(1200);await p.locator('.window .say textarea').first().fill(task.say);await p.locator('.window .say textarea').first().press('Enter');await wait(800);
 let late=false;while(await busy()){if(Date.now()-a>480000){late=true;break;}await wait(300);}
 const ms=Date.now()-a,model={dollars:+cost.toFixed(4),asks,ran};await wait(1500);
 await p.screenshot({path:`${OUT}/made.png`}).catch(()=>{});
 const made=await p.evaluate(()=>tab.desk.windows().map(w=>({name:w.name,key:w.key,file:w.file,app:!!w.app,problems:w.problems??[]})));
 const files=await p.evaluate(async()=>(await tab.cosmic('files')).files.filter(f=>/^apps\//.test(f.path)).map(f=>f.path)),code={};for(const f of files)code[f]=await read(f);
 log('apps.json',code);
 let parts={},error;
 try{
  const box=p.locator('.window.apps, .window:has(iframe)').last();await box.waitFor({timeout:5000});
  let frame=await box.locator('iframe').count()?await (await box.locator('iframe').first().elementHandle()).contentFrame():null;while(frame?.childFrames().length)frame=frame.childFrames()[0];const at=frame?frame.locator('body'):box.locator('.body');
  const text=()=>at.innerText().catch(()=>''),until=async(does,want,most=12000)=>{let got;for(const end=Date.now()+most;Date.now()<end;await wait(100)){got=await does();if(want(got))return got;}return got;};
  p.setDefaultTimeout(6000);
  const place=box.locator('canvas, iframe, .body').first(),spot=async part=>{const {x,y,width,height}=await place.boundingBox();return [x+width*part,y+height*.6];};
  if(task.moves){await box.locator('h2').click();await wait(400);}
  const shot=async name=>{const got=await box.screenshot({path:name&&`${OUT}/${name}.png`,caret:'hide'});return require('crypto').createHash('sha1').update(got).digest('hex');};
  const more={shot,rests:async most=>{for(const end=Date.now()+most;Date.now()<end;){const one=await shot();await wait(1200);if(one===await shot())return true;}return false;},
   keys:async()=>{if(frame){await box.locator('iframe').first().focus();await frame.evaluate(()=>self.focus());}},press:async part=>p.mouse.click(...await spot(part)),over:async part=>p.mouse.move(...await spot(part))};
  parts=await task.check({...more,p,at,wait,put,read,text,until,all:()=>at.evaluate(b=>b.innerText+' '+[...b.querySelectorAll('textarea, input')].map(x=>x.value).join(' ')).catch(()=>''),button:name=>at.getByRole('button',{name}),field:async()=>at.locator('input:visible:not([type=checkbox]):not([type=radio]), textarea:visible').first()});
 }catch(e){error=e.message.slice(0,400);}
 await p.screenshot({path:`${OUT}/checked.png`}).catch(()=>{});
 const after=await p.evaluate(()=>tab.desk.windows().filter(w=>w.app).flatMap(w=>w.problems??[])).catch(()=>[]);over=true;await replies;
 const ok=!error&&!late&&Object.values(parts).length>0&&Object.values(parts).every(Boolean);
 return {arm:ARM,rep:+REP,name,ok,parts,error,late,ms,...model,asked,reached:[...new Set(reached)],made,after,bytes:Object.values(code).reduce((n,x)=>n+(x?.length??0),0),files};
 }finally{await ctx.close().catch(()=>{});fs.rmSync(OUT+'/profile',{recursive:true,force:true});}
}
(async()=>{
 fs.mkdirSync(ROOT,{recursive:true});
 for(const name of only.length?only:Object.keys(TASKS)){
  let got;try{got=await one(name);}catch(e){got={arm:ARM,rep:+REP,name,ok:false,broken:e.message.slice(0,500)};}
  fs.appendFileSync(ROOT+'/results.jsonl',JSON.stringify(got)+'\n');console.log(got.ok?'ok  ':'FAIL',ARM,REP,name,JSON.stringify({parts:got.parts,error:got.error,broken:got.broken,ms:got.ms,asks:got.asks,dollars:got.dollars,bytes:got.bytes}));
 }
 process.exit(0);
})();
