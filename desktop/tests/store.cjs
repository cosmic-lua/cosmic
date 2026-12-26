// `cosmic store` between two browsers with one passkey, by way of the store itself (desktop/store), which runs in Cloudflare's own runtime on
// this machine: WRANGLER names that program.
const L=require('./lib.cjs'),fs=require('fs'),path=require('path'),assert=require('assert'),{spawn}=require('child_process'),{createHash}=require('crypto');const PORT=8789,AT=`http://localhost:${PORT}`,INVITE='an invite of the test';
const from=path.resolve(__dirname,'../store'),dir=fs.mkdtempSync(L.dir+'/store-');for(const name of ['server.js','wrangler.json'])fs.copyFileSync(`${from}/${name}`,`${dir}/${name}`);
fs.writeFileSync(dir+'/.dev.vars',`INVITE_TEST='${JSON.stringify({hash:createHash('sha256').update(INVITE).digest('hex'),desk:1,door:4,bytes:20e6})}'\n`);
const server=spawn(process.env.WRANGLER??'wrangler',['dev','--port',PORT],{cwd:dir,detached:true,stdio:'ignore',env:{...process.env,WRANGLER_SEND_METRICS:'false',CI:'1'}});const over=()=>{try{process.kill(-server.pid)}catch{}};
/** One keeper of passkeys for all browsers, as Chromium's own test one gives no other browser what makes its secrets. */
const keeper=()=>{const id=new Uint8Array(16).fill(7),rest={type:'public-key',id:'x',rawId:id.buffer};
 navigator.credentials.create=async()=>({...rest,getClientExtensionResults:()=>({prf:{enabled:true}})});
 navigator.credentials.get=async({publicKey:{allowCredentials:[one]=[],extensions}})=>{self.any=!one;const key=await crypto.subtle.importKey('raw',new Uint8Array(32).fill(9),{name:'HMAC',hash:'SHA-256'},false,['sign']);const first=await crypto.subtle.sign('HMAC',key,extensions.prf.eval.first);return {...rest,getClientExtensionResults:()=>({prf:{results:{first}}})};};};
const device=async name=>{const d=L.dir+'/store-of-'+name;fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d);await t.ctx.addInitScript(keeper);await t.p.evaluate(at=>{localStorage['tab-os.test-store']=at;},AT);await t.p.reload();await t.idle();
 const says=(what,ms=20000)=>t.p.waitForFunction(w=>[...document.querySelectorAll('.term')].at(-1).innerText.includes(w),what,{timeout:ms}).catch(async()=>{throw new Error(`${name} never says ${what}: ${(await t.text()).slice(-600)}`);});
 const opened=async()=>{await t.p.waitForFunction(()=>!gate.hidden&&!act.hidden&&!act.disabled);await t.p.click('#act');await t.idle();};
 return Object.assign(t,{says,opened,again:async()=>{await t.p.reload();await opened();},ask:what=>t.p.evaluate(what=>tab.cosmic('store',{what}),what),write:(path,text)=>t.p.evaluate(([path,text])=>tab.kernel.write(path,new TextEncoder().encode(text)),[path,text]),
  read:path=>t.p.evaluate(path=>tab.cosmic('read',{path}).then(({blob})=>blob.text(),()=>null),path),secret:name=>t.p.evaluate(async name=>(await tab.cosmic('secret',{name})).value,name),folder:async begins=>(await t.p.evaluate(async()=>(await tab.cosmic('files')).files.map(({path})=>path))).filter(path=>path.startsWith(begins)).map(path=>path.replace(/^[^/]+/,''))});};
(async()=>{
for(let left=150;!await fetch(AT).then(()=>true,()=>false);left--){if(!left)throw new Error('the store does not start');await new Promise(done=>setTimeout(done,200));}
const mac=await device('mac'),phone=await device('phone');
// To ask what it does stores nothing.
for(const line of ['cosmic store --help','cosmic help store'])assert.match(await mac.run(line),/usage: cosmic store/);assert.match(await mac.run('cosmic store'),/on this device alone/);
await mac.write('notes.md','a note');await mac.write('both.txt','first');await mac.p.evaluate(()=>tab.cosmic('secret',{name:'openrouter',value:'sk-or-v1-of-a-test'}));
await mac.type('cosmic store on');await mac.says('Invite code: ');await mac.type('no invite');await mac.idle();assert.match(await mac.text(),/no such invite/);assert(!await mac.p.evaluate(()=>tab.locked()));
await mac.type('cosmic store on');await mac.p.waitForFunction(()=>document.querySelector('.live input[type=password]'));await mac.type(INVITE);await mac.says('it locks this one too');await mac.says('Stored. On another device');await mac.idle();assert(await mac.p.evaluate(()=>tab.locked()));assert(!(await mac.text()).includes(INVITE));assert.match(await mac.run('cosmic store'),/last save here was at .*\d/);
// The passkey alone opens it elsewhere. A no changes nothing.
await phone.write('mine.txt','of the phone');await phone.write('both.txt','other');
await phone.type('cosmic store open');await phone.says('Open it here?');assert(await phone.p.evaluate(()=>self.any));await phone.type('no');await phone.idle();assert.equal(await phone.read('mine.txt'),'of the phone');assert(!await phone.p.evaluate(()=>tab.locked()));
await phone.type('cosmic store open');await phone.p.waitForFunction(()=>[...document.querySelectorAll('.term')].at(-1).innerText.split('Open it here?').length>2);const loaded=phone.p.waitForEvent('load');await phone.type('yes');await loaded;await phone.opened();
assert.equal(await phone.read('notes.md'),'a note');assert.equal(await phone.read('mine.txt'),null);assert.equal(await phone.secret('openrouter'),'sk-or-v1-of-a-test');assert.deepEqual((await phone.folder('before-')).filter(path=>/mine|both/.test(path)),['/both.txt','/mine.txt']);
// What one saves is there when the other loads, which changed nothing.
await phone.write('new.txt','from the phone');await phone.ask('save');await mac.again();assert.equal(await mac.read('new.txt'),'from the phone');assert.equal(await mac.p.evaluate(()=>document.querySelectorAll('#carry').length),0);
// Both changed: the person says which goes on, here the other, and nothing is lost.
await phone.write('both.txt','of the phone');await phone.ask('save');await mac.write('both.txt','of the mac');await mac.ask('save');await mac.p.waitForSelector('#carry');assert.match(await mac.p.textContent('#carry'),/This one changed too/);
const anew=mac.p.waitForEvent('load');await mac.p.click('#carry button:text("Go on with that one")');await anew;await mac.opened();assert.equal(await mac.read('both.txt'),'of the phone');const [aside]=await mac.p.evaluate(async()=>(await tab.cosmic('files')).files.map(({path})=>path).filter(path=>/^before-.*both/.test(path)).sort().reverse());assert((await Promise.all((await mac.p.evaluate(async()=>(await tab.cosmic('files')).files.map(({path})=>path))).filter(path=>/^before-.*both/.test(path)).map(path=>mac.read(path)))).includes('of the mac'),aside);
// Here this one, at the start of the page.
await mac.ask('save');await mac.write('both.txt','of the mac again');await mac.ask('save');await phone.write('both.txt','of the phone again');await phone.p.reload();await phone.p.waitForFunction(()=>!gate.hidden&&!act.disabled);await phone.p.click('#act');await phone.p.waitForSelector('#carry');await phone.p.click('#carry button:text("Keep this one")');await phone.idle();
assert.equal(await phone.read('both.txt'),'of the phone again');assert.deepEqual(await phone.folder('elsewhere-').then(all=>all.filter(path=>/both/.test(path)).slice(-1)),['/both.txt']);await phone.ask('save');await mac.again();assert.equal(await mac.read('both.txt'),'of the phone again');
// What is typed in an editor and not saved is kept, where the other one goes on.
await mac.p.evaluate(()=>tab.edit('both.txt'));await mac.p.waitForSelector('.win textarea, textarea');await mac.p.locator('textarea').last().fill('half a word');await phone.write('both.txt','and on');await phone.ask('save');for(let left=50;!/half a word/.test(await mac.secret('desk'));left--){assert(left,'the text is not kept');await mac.p.waitForTimeout(100);}await mac.ask('save');await mac.p.waitForSelector('#carry');
const third=mac.p.waitForEvent('load');await mac.p.click('#carry button:text("Go on with that one")');await third;await mac.opened();assert.equal(await mac.read('both.txt'),'and on');assert((await Promise.all((await mac.p.evaluate(async()=>(await tab.cosmic('files')).files.map(({path})=>path))).filter(path=>path.endsWith('.unsaved')).map(path=>mac.read(path)))).includes('half a word'));
// A store that does not answer keeps nobody out.
await phone.p.evaluate(()=>{localStorage['tab-os.test-store']='http://localhost:8792';});const dumb=require('http').createServer(()=>{}).listen(8792,'127.0.0.1');await phone.again();dumb.closeAllConnections();dumb.close();assert.equal(await phone.read('both.txt'),'and on');await phone.p.evaluate(at=>{localStorage['tab-os.test-store']=at;},AT);await phone.again();
// An agent has none of it.
assert.match(await mac.p.evaluate(async()=>{const {Verbs}=await import(document.querySelector('script[type=module]').src.replace(/app\.js.*/,'verbs.js'));return new Verbs(null,null,{},{}).run(['store'],{}).then(()=>'it ran',error=>error.message);}),/person's to run/);
// It ends for all devices, and each keeps what it has.
await mac.type('cosmic store off');await mac.says('Delete it?');await mac.type('yes');await mac.says('Deleted.');await mac.idle();await phone.write('late.txt','late');await phone.ask('save');assert.match(await phone.run('cosmic store'),/on this device alone/);assert.equal(await phone.read('notes.md'),'a note');
await mac.ctx.close();await phone.ctx.close();over();console.log('good')})().catch(e=>{console.log('ERR',e.stack);over();process.exit(1)});
