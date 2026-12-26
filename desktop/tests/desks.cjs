// Several desktops in one browser: each has its files, its address and its tab, and none of what is done to one touches another.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const dir=L.dir+'/desks';fs.rmSync(dir,{recursive:true,force:true});const t=await L.open(dir),{ctx,p}=t,AT=new URL('/',p.url()).href;await t.idle();
const page=async at=>{const p=await ctx.newPage();p.on('pageerror',e=>console.log('pageerror',e.message));await p.goto(AT+at);return p;};
const up=p=>p.waitForFunction(()=>document.querySelector('.term')&&gate.hidden&&tab.front().idle,null,{timeout:60000});
const gate=(p,what)=>p.waitForFunction(what=>!document.querySelector('#gate').hidden&&document.querySelector('#gate').innerText.includes(what),what,{timeout:30000}).catch(async()=>{throw new Error(`the page never says ${what}: ${await p.evaluate(()=>document.body.innerText.slice(0,600))}`);});
const write=(p,path,text)=>p.evaluate(([path,text])=>tab.kernel.write(path,new TextEncoder().encode(text)),[path,text]);
const read=(p,path)=>p.evaluate(path=>tab.cosmic('read',{path}).then(({blob})=>blob.text(),()=>null),path);
const id=p=>p.evaluate(async()=>(await tab.cosmic('store',{what:'id'})).id);
const kept=()=>p.evaluate(async()=>{const all=[];for await(const [name,at] of (await navigator.storage.getDirectory()).entries()){const file=await at.getFileHandle?.('id').then(f=>f.getFile()).catch(()=>null);all.push([name,await file?.text()??'']);}return all;});
const noted=async id=>{for(let left=100;!(await kept()).some(([,one])=>one===id);left--){assert(left,`${id} is not noted`);await p.waitForTimeout(100);}};
// One alone opens at the plain address, which stays plain.
const a=await id(p);await noted(a);await write(p,'which.txt','the first');assert.equal(new URL(p.url()).hash,'');assert.match(await t.run('cosmic desktops'),new RegExp(`${a}  http://localhost:8090/#${a}  this one\\nA new one: http://localhost:8090/#new`));
// Another beside it, with both open.
let q=await page('#new');await up(q);const b=await id(q);assert.notEqual(a,b);await noted(b);assert.equal(await read(q,'which.txt'),null);await write(q,'which.txt','the second');await q.waitForFunction(b=>location.hash==='#'+b,b);assert.equal(await read(p,'which.txt'),'the first');
// Loaded again it is the same one, and no third.
await q.reload();await up(q);assert.equal(await read(q,'which.txt'),'the second');assert.equal((await kept()).length,2);await q.close();
// What a cut-off start left goes, but not what another tab makes just now.
await p.evaluate(async()=>{const root=await navigator.storage.getDirectory();for(const name of ['tab-os-5','tab-os-6','older'])await root.getDirectoryHandle(name,{create:true});navigator.locks.request('desk tab-os-6',()=>new Promise(()=>{}));});
// The plain address has the person pick.
q=await page('');await gate(q,'Your desktops');assert.deepEqual((await kept()).map(([name])=>name).filter(name=>/^(tab-os-[56]|older)$/.test(name)),['tab-os-6']);
const rows=await q.locator('#gate .other').allInnerTexts();assert(rows.some(row=>row.startsWith(a)&&row.includes('open in another tab')),rows.join('|'));assert(rows.some(row=>row.startsWith(b)&&/used .*\d/.test(row)),rows.join('|'));
await q.click(`#gate .other:has-text("${a}")`);await gate(q,'This desktop is open in another tab');await q.click('#gate .other:has-text("Your desktops")');await gate(q,'Which one');
await q.click(`#gate .other:has-text("${b}")`);await up(q);assert.equal(await read(q,'which.txt'),'the second');assert.equal(new URL(q.url()).hash,'#'+b);
// A link that brings an invite waits until one is picked.
const r=await page('#invite=short');await gate(r,'Your desktops');await r.click('#gate .other:has-text("A new desktop")');await r.waitForFunction(()=>document.body.innerText.includes('is not whole'),null,{timeout:60000});const c=await id(r);await noted(c);
// One that was erased in another tab meanwhile is not made anew under its name.
const s=await page('');await gate(s,'Which one');await p.evaluate(async()=>{const root=await navigator.storage.getDirectory();for(const name of ['key','lock','id','whole']){const at=await root.getDirectoryHandle('tab-os-7',{create:true}),file=await(await at.getFileHandle(name,{create:true})).createWritable();await file.write({key:'AA==',lock:'',id:'aaaa',whole:'yes'}[name]);await file.close();}});
await s.reload();await gate(s,'aaaa');await p.evaluate(async()=>(await navigator.storage.getDirectory()).removeEntry('tab-os-7',{recursive:true}));await s.click('#gate .other:has-text("aaaa")');await s.waitForFunction(()=>!gate.hidden&&gate.innerText.includes('Which one')&&!gate.innerText.includes('aaaa'));await s.close();
// To erase one leaves the others.
await r.locator('.live .entry').last().fill('cosmic erase');await r.keyboard.press('Enter');await r.waitForFunction(()=>document.querySelector('.term').innerText.includes('Type yes'));await Promise.all([r.waitForNavigation(),(async()=>{await r.locator('.live .entry').last().fill('yes');await r.keyboard.press('Enter');})()]);await gate(r,'Your desktops');assert(!(await kept()).some(([,one])=>one===c));assert.equal(await read(q,'which.txt'),'the second');
// Another address in the same tab leads to the other desktop; one that is not here asks for its passkey.
await r.evaluate(()=>{location.hash='zzzz';});await gate(r,'Desktop zzzz');await gate(r,'It is not in this browser');await r.click('#gate .other');await gate(r,'Which one');await r.close();
await p.close();await q.evaluate(a=>{location.hash=a;},a);await q.waitForFunction(a=>self.gate?.hidden&&location.hash==='#'+a,a);await up(q);assert.equal(await read(q,'which.txt'),'the first');
// A page from before several desktops holds all of them: this one stays away.
await q.close();const old=await ctx.newPage();await old.goto(AT+'icon-192.png');await old.evaluate(()=>new Promise(done=>navigator.locks.request('tab-os',()=>{done();return new Promise(()=>{});})));const late=await page('#'+a);await gate(late,'is open in another tab');
await ctx.close();
// Two tabs at a first visit make one desktop.
fs.rmSync(dir,{recursive:true,force:true});const two=await require('playwright').chromium.launchPersistentContext(dir);const both=[await two.newPage(),await two.newPage()];await Promise.all(both.map(p=>p.goto(AT)));await Promise.all(both.map(p=>p.waitForFunction(()=>document.querySelector('.term')||!gate.hidden,null,{timeout:30000})));assert.equal((await Promise.all(both.map(p=>p.evaluate(()=>gate.hidden)))).filter(Boolean).length,1);await two.close();
})().catch(e=>{console.log(e);process.exit(1);});
