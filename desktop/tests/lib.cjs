// run.mjs: no test
const chromium=require('playwright')[process.env.BROWSER??'chromium']; const {execSync}=require('child_process'),fs=require('fs'),os=require('os');
/** Where the tests keep browsers' profiles and pictures. */
exports.dir=process.env.COSMIC_DESKTOP_WORK??os.tmpdir()+'/cosmic-desktop'; fs.mkdirSync(exports.dir,{recursive:true});
exports.key=()=>JSON.parse(execSync('curl -s "http://127.0.0.1:8080/key?v=151"')).publicKey;
exports.open=async(prof,{offer,...opt}={})=>{
 const ctx=await chromium.launchPersistentContext(prof,{viewport:{width:1200,height:760},deviceScaleFactor:1,ignoreHTTPSErrors:true,...opt});
 // The galaxy is left early, as by a key.
 if(!process.env.LINGER)await ctx.addInitScript(()=>{if(self!==top)return;const skip=setInterval(()=>{if(document.querySelector('.term')||document.querySelector('#gate:not([hidden])'))clearInterval(skip);else dispatchEvent(new Event('keydown'));},30);});
 const p=ctx.pages()[0]??await ctx.newPage(); p.on('console',m=>console.log('console',m.text().slice(0,300))); p.on('pageerror',e=>console.log('pageerror',e.message));
 p.on('dialog',d=>d.accept());await p.goto(process.env.URL??'http://localhost:8090/');
 if(!offer){await p.waitForFunction(()=>document.querySelector('.term')||!gate.hidden,null,{timeout:60000}).catch(()=>{});await p.evaluate(()=>self.tab?.leave_open?.()).catch(()=>{});}
 const text=()=>p.evaluate(()=>{const e=[...document.querySelectorAll('.term')].at(-1);e?.classList.add('whole');const text=e?.innerText??'';e?.classList.remove('whole');return text;});
 const idle=(ms=60000)=>p.waitForFunction(()=>document.querySelector('.term')&&tab.front().idle&&!tab.front().holds,null,{timeout:ms}).catch(async e=>{console.log('no prompt; the page has:',await Promise.race([p.evaluate(()=>document.body.innerText.slice(-600)).catch(e=>e.message),new Promise(r=>setTimeout(r,5000,'no answer'))]));throw e;});
 const type=async l=>{await p.locator('.live .entry').last().fill(l);await p.keyboard.press('Enter');};
 const run=async(l,ms=60000)=>{const a=Date.now(),was=(await text()).length;await type(l);await idle(ms).catch(()=>console.log('TIMEOUT'));const t=await text();console.log(`--- ${l} (${Date.now()-a} ms)\n`+t.slice(was).slice(0,+(process.env.MAX||900)));return t.slice(was);};
 /** Waits until the tab is on its tailnet. Here, as waitForFunction takes a promise for a yes. */
 const joined=async()=>{for(let left=200;left--;await p.waitForTimeout(200))if(await p.evaluate(async()=>(await tab.cosmic('hello')).up))return;throw new Error('the tab did not join');};
 /** Gives the person's yes for hosts, by their names in `cosmic desktop hosts`. */
 const lets=(...names)=>p.evaluate(async names=>{for(const name of names)await tab.desk.hosts.add(name);},names);
 /** Writes `words` to the first chat, or that which is in front, at its foot, on nothing that is lit there; `tells` sends them too. */
 const compose=async words=>{
  await p.locator('.told .ui-feed').first().waitFor();
  await p.evaluate(()=>{const chats=tab.desk.windows().filter(w=>w.chat&&!w.terminal);if(!chats.some(w=>w.node.matches('.front')))tab.desk.front(chats[0]);});
  const form=p.locator('#remark'),none=form.getByRole('button',{name:'Leave these words out'});
  if(!await form.isVisible()){await p.locator('#comment').click();await p.waitForTimeout(150);}
  if(await none.isVisible())await none.click();
  await form.locator('textarea').fill(words);
 },tells=async words=>{await compose(words);await p.locator('#remark .main').click();await p.waitForFunction(()=>document.querySelector('#remark').hidden);};
 return {ctx,p,text,idle,type,run,joined,lets,compose,tells,who:()=>p.evaluate(()=>tab.cosmic('status').then(({dns,name,address})=>`${dns||name}  ${address}`,()=>''))};
};
