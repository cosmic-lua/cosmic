// The page as an app: kept whole, started with no network, moved to a new version, and rid of its service worker.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert'),{execSync,spawn}=require('child_process');(async()=>{
const site=L.dir+'/site',d=L.dir+'/p1',tree=require('path').resolve(__dirname,'../..'),root=tree+'/desktop',page='/cmd/cosmic/static/desktop',sh=(c)=>execSync(c,{encoding:'utf8'}).trim();fs.rmSync(d,{recursive:true,force:true});fs.rmSync(site,{recursive:true,force:true});fs.mkdirSync(site);
const a=sh(`sh ${root}/publish.sh ${site}`);let server;process.on('exit',()=>server?.kill());const up=async()=>{server=spawn('node',[root+'/serve.mjs',site+'/','8092'],{stdio:['ignore','pipe','ignore']});await new Promise((done,fail)=>{server.stdout.once('data',done);server.once('exit',code=>fail(new Error('the server ended: '+code)));})};await up();
process.env.URL='http://localhost:8092/your/terminal';let t=await L.open(d);await t.idle();const caches_=()=>t.p.evaluate(async()=>{const o={};for(const n of await caches.keys())o[n]=(await (await caches.open(n)).keys()).length;return JSON.stringify(o)}),version=()=>t.p.evaluate(()=>document.querySelector('script[src]').getAttribute('src'));
/** Waits until the version `of` is kept, alone and whole: its page is put there last (sw.js). */
const settle=async of=>{for(let i=0;i<80;i++){if(await t.p.evaluate(async name=>(await caches.keys()).join()===name&&!!await (await caches.open(name)).match('/'),'desk-'+of))return;await t.p.waitForTimeout(500)}assert.fail(`${of} is not kept: ${await caches_()}`)};
await settle(a);server.kill();
for(let i=0;i<2;i++){const t0=Date.now();await t.p.reload();await t.idle();console.log('no network, prompt',Date.now()-t0);assert.equal(await version(),'/'+a+'/app.js')}
assert.match(await t.run('cosmic status'),/updates +not known: localhost did not answer/);
await t.run('ls');assert.match(await t.run('cosmic sql "SELECT count(*) FROM stars" stars.csv'),/count.*\n+\s*\d+/);assert.match(await t.run('cosmic sky.tl'),/Drew sky\.svg/);await t.run('open sky.svg');await t.run('open guide');const titles=await t.p.locator('.window h2').allInnerTexts();console.log('titles',titles);assert(['Terminal','sky.svg','Guide'].every(one=>titles.some(title=>title.startsWith(one))));await t.p.locator('.guide button').first().waitFor();
await t.ctx.close();t=await L.open(d);await t.idle();assert.equal(await version(),'/'+a+'/app.js');
// A new version.
const v2=L.dir+'/v2';fs.rmSync(v2,{recursive:true,force:true});for(const f of [page,'/desktop','/cmd/cosmic/tabos'])fs.cpSync(tree+f,v2+f,{recursive:true});fs.appendFileSync(v2+page+'/stars.js','// 2\n');const b=sh(`sh ${v2}/desktop/publish.sh ${site}`);await up();
assert.match(await t.run('cosmic status'),new RegExp(`version +\\d{8}-\\w{40}\\S*, page ${a}\\nupdates +there is a newer version`));await t.run('echo kept > a.txt');await t.run('edit a.txt');await t.p.locator('.window .editor textarea').fill('a draft');
// What runs is told, and ends once the person says so. A message that is not sent comes back.
await t.run('open chat');await t.p.locator('.say textarea').fill('not sent');await t.p.locator('.live .entry').first().focus();await t.run('open terminal');await t.p.waitForFunction(()=>document.querySelectorAll('.term').length===2);await t.idle();
const first=t.p.locator('.live .entry').first();await first.fill('sleep 700 &');await first.press('Enter');await t.p.waitForFunction(()=>tab.desk.windows().some(w=>tab.desk.runs(w).length));await first.fill('sleep 600');await first.press('Enter');await t.p.locator('.live .entry').last().focus();
assert.match(await t.run('cosmic status'),/runs +“Terminal”: sleep 600\n +“Terminal”: sleep 700\n/);const asked=n=>t.p.waitForFunction(n=>[...document.querySelectorAll('.term')].at(-1).innerText.split('Type yes: ').length>n,n);
await t.type('cosmic update');await asked(1);assert.match(await t.text(),/ends what runs:\n\n +“Terminal”: sleep 600\n +“Terminal”: sleep 700\n/);await t.type('no');await t.idle();assert.match(await t.text(),/Nothing was changed/);assert.match(await t.run('cosmic status'),/sleep 600/);
await t.type('cosmic update');await asked(2);
// What began while it asked is told before it ends.
await first.press('Control+c');await t.p.waitForFunction(()=>!JSON.stringify(tab.desk.windows().map(w=>tab.desk.runs(w))).includes('sleep 600'));await first.fill('sleep 800');await first.press('Enter');await t.p.waitForFunction(()=>JSON.stringify(tab.desk.windows().map(w=>tab.desk.runs(w))).includes('sleep 800'));await t.p.locator('.live .entry').last().focus();
await t.type('yes');await asked(3);assert.match(await t.text(),/ends what runs:\n\n +“Terminal”: sleep 800\n[^]*Type yes: $/);await t.type('yes');await t.p.waitForFunction(b=>document.querySelector('script[src]')?.getAttribute('src')==='/'+b+'/app.js',b);await t.idle();assert.equal(await t.p.locator('.say textarea').inputValue(),'not sent');await t.p.evaluate(()=>[...document.querySelectorAll('.window')].find(w=>w.querySelector('.say')).querySelector('.close').click());assert.equal(await t.p.locator('.window .editor textarea').inputValue(),'a draft');await t.p.evaluate(()=>[...document.querySelectorAll('.window')].find(w=>w.querySelector('.editor')).querySelector('.close').click());assert.match(await t.text(),/There is a newer version/);await settle(b);
assert.match(await t.run('cosmic status'),/runs +nothing/);await t.type('exit');await t.p.waitForFunction(()=>document.querySelectorAll('.term').length===1);await t.p.locator('.live .entry').focus();
assert.match(await t.run('cosmic status'),new RegExp(`page ${b}\\nupdates +none`));assert.match(await t.run('cosmic update'),/This is the newest version/);
// Any name after /your/ is the desktop, the older addresses lead there, and elsewhere there is nothing.
const at=async(path,status)=>assert.equal((await t.p.goto('http://localhost:8092'+path)).status(),status),title=name=>t.p.waitForFunction(name=>document.title===name,name);
await at('/your/time-machine',404);await t.idle();await title('cosmic as your time machine');assert.match(await t.text(),/Your time machine is not here yet/);assert.match(await t.run('ls'),/sky\.tl/);
await at('/your-database#x',200);await t.idle();await title('cosmic as your database');assert.equal(t.p.url(),'http://localhost:8092/your/database#x');
await at('/your',404);await t.idle();await title('cosmic');assert.equal(t.p.url(),'http://localhost:8092/your/');
server.kill();assert((await t.p.goto('http://localhost:8092/your/time-machine')).ok());await t.idle();await title('cosmic as your time machine');await up();
await at('/your/%3Cb%3E%20x',404);await t.idle();await title('cosmic');
await at('/nothing',404);await t.p.getByText('Nothing is here').waitFor();await t.p.locator('#act').click();await t.idle();assert.equal(t.p.url(),'http://localhost:8092/');
// /invite opens the window that asks for one, with no network too; loaded again, it is the desktop. What a link brings is answered in its place.
const heads=()=>t.p.locator('.window h2').allInnerTexts(),asks=async on=>{await t.idle();if(on)await t.p.locator('.window h2',{hasText:'Ask for an invite'}).waitFor();else assert(!(await heads()).includes('Ask for an invite'));assert.equal(t.p.url(),'http://localhost:8092/');};
await at('/invite',200);await asks(true);await t.p.waitForTimeout(2500);await t.p.reload();await t.idle();await t.p.waitForTimeout(500);await asks(false);
await at('/invite#invite='+'a'.repeat(25),200);await t.p.locator('.window h2',{hasText:'Keep your desktop'}).waitFor();await asks(false);
server.kill();for(const path of ['/invite','/invite.html']){assert((await t.p.goto('http://localhost:8092'+path)).ok(),path);await asks(true);}await up();
// The page before this one may have the store's files open a moment longer, as `other` has here: this one waits for them.
fs.writeFileSync(site+'/files.js',`onmessage=async()=>{const root=await navigator.storage.getDirectory(),held=[];for await(const [name,at] of root.entries())if(name.startsWith('tab-os'))for(;;)try{held.push(await(await at.getFileHandle('pool')).createSyncAccessHandle());break}catch(e){await new Promise(r=>setTimeout(r,20))}postMessage(held.length);setTimeout(()=>held.forEach(one=>one.close()),4000)}`);
const other=await t.ctx.newPage();await other.goto('http://localhost:8092/nothing');await t.p.goto('about:blank');assert.equal(await other.evaluate(()=>new Promise((has,fail)=>{const one=new Worker('/files.js');one.onerror=e=>fail(new Error(e.message));one.onmessage=e=>has(e.data);one.postMessage(0)})),1);
await t.p.goto(process.env.URL);await t.idle();await other.close();
// The end of it.
fs.copyFileSync(tree+page+'/sw-off.js',site+'/sw.js');await t.p.reload();await t.idle();await t.p.waitForFunction(async()=>!(await caches.keys()).length&&!(await navigator.serviceWorker.getRegistrations()).length,null,{polling:200});
await t.p.reload();await t.idle();assert.match(await t.run('ls'),/sky\.tl/);await t.ctx.close();server.kill();fs.rmSync(v2,{recursive:true})})().catch(e=>{console.log(e);process.exit(1)})
