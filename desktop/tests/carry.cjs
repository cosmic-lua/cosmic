// The desktop goes elsewhere: `cosmic download` saves a cosmic with all of it in, which runs, and whose own page opens it
// with the key alone, behind a passkey of that address.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert'),{spawn,execFileSync}=require('child_process');const PORT=8095,AT=`127.0.0.1:${PORT}`,FILE=L.dir+'/my-cosmic';let served;(async()=>{
const passkeys=async t=>{const c=await t.ctx.newCDPSession(t.p);await c.send('WebAuthn.enable');await c.send('WebAuthn.addVirtualAuthenticator',{options:{protocol:'ctap2',ctap2Version:'ctap2_1',transport:'internal',hasResidentKey:true,hasUserVerification:true,hasPrf:true,isUserVerified:true,automaticPresenceSimulation:true}});};
const fresh=async(name,how)=>{const d=L.dir+'/carry-'+name;fs.rmSync(d,{recursive:true,force:true});return L.open(d,how);};
const secret=(t,name)=>t.p.evaluate(async name=>(await tab.cosmic('secret',{name})).value,name);
/** Runs `cosmic download`, and saves its file: its key. */
const download=async t=>{await t.type('cosmic download');await t.p.waitForSelector('#carry',{timeout:60000});const key=await t.p.textContent('#carry code');assert.match(key,/^([a-z0-9]{5}-){4}[a-z0-9]{5}$/);const [file]=await Promise.all([t.p.waitForEvent('download'),t.p.click('#carry .main')]);assert.equal(file.suggestedFilename(),'my-cosmic');await file.saveAs(FILE);await t.p.click('#carry button:text("Done")');await t.idle();assert.match(await t.text(),/Saved\. Where you want/);assert(!(await t.text()).includes(key.slice(0,11)));return key;};
/** Serves the page of the file, which came with no mode that lets it run. */
const serve=async()=>{fs.chmodSync(FILE,0o644);execFileSync('sh',[FILE,'hash',FILE]);served=spawn('sh',[FILE,'desktop','--listen',AT],{stdio:['ignore','ignore','pipe']});await new Promise((done,fail)=>{served.stderr.on('data',text=>/the desktop is at/.test(text)&&done());served.on('exit',code=>fail(new Error('it stopped: '+code)));});};
const ended=()=>new Promise(done=>{served.removeAllListeners('exit');served.on('exit',done);served.kill();});

let t=await fresh('from');await t.idle();
await t.run('echo print\\(40 + 2\\) > sum.tl');await t.run('mkdir empty');
await t.p.evaluate(async()=>{await tab.cosmic('secret',{name:'openrouter',value:'sk-or-v1-of-a-test'});await tab.kernel.write('theirs.tl',new TextEncoder().encode('print("agent")'),{inside:true});});
// What an agent writes while the file is made has its mark in it, or is not in it.
await t.p.evaluate(()=>{const {kernel}=tab;self.late=(async()=>{for(let i=0;!document.getElementById('carry');i++){await kernel.write(`late${i}.tl`,new TextEncoder().encode('print(2)'),{inside:true});await new Promise(done=>setTimeout(done,10));}})();});
let key=await download(t);await t.ctx.close();
assert(!fs.readFileSync(FILE).includes('sk-or-v1-of-a-test'));
await serve();const URL=process.env.URL=`http://localhost:${PORT}/`;
// The number leads to the name, where a browser has passkeys.
assert.equal((await fetch(`http://${AT}/`,{redirect:'manual'})).headers.get('location'),URL);

t=await fresh('to',{offer:true});await passkeys(t);const {p}=t;await p.waitForSelector('#gate input');
await p.fill('#gate input','aaaaa-aaaaa-aaaaa-aaaaa-aaaaa');await p.click('#act');await p.waitForFunction(()=>/does not open/.test(note.textContent)&&!act.disabled);
// No passkey was made for it. Loaded again where one was, before it is open, it is offered again behind that.
assert.equal(await p.evaluate(()=>mode.textContent),'');
await p.evaluate(()=>{const post=Worker.prototype.postMessage;Worker.prototype.postMessage=function(message,...more){if(message.do==='unpack'&&message.name)self.stopped=true;else post.call(this,message,...more);};});
await p.fill('#gate input',key);await p.click('#act');await p.waitForFunction(()=>self.stopped);await p.reload();await p.waitForFunction(()=>/passkey/.test(act.textContent)&&!act.disabled);await p.click('#act');await p.waitForSelector('#gate input');
await p.fill('#gate input',key.toUpperCase());await p.click('#act');await t.idle();
const same=async()=>{assert.match(await t.run('cosmic sum.tl; ls'),/42[^]*empty/);assert.equal(await secret(t,'openrouter'),'sk-or-v1-of-a-test');assert.equal(await p.evaluate(()=>tab.kernel.marks.get('theirs.tl')),'agent');};
await same();
const late=await p.evaluate(async()=>{const all=(await tab.cosmic('files')).files.map(({path})=>path).filter(path=>/^late/.test(path));return [all.length,all.filter(path=>tab.kernel.marks.get(path)!=='agent')];});assert(late[0]>0);assert.deepEqual(late[1],[]);
// No program there finds the sealed part, though the page has it.
assert.equal((await fetch(URL+'state.sealed')).status,200);
await t.p.evaluate(()=>tab.kernel.write('find.tl',new TextEncoder().encode(`local Store = require("cosmic.store") local n = 0 for _, db in ipairs(Store.databases()) do n = n + #(db:rows("SELECT 1 FROM payload WHERE path = 'desktop/state.sealed'") or {}) end print("sealed parts: " .. tostring(n))`)));
assert.match(await t.run('cosmic find.tl'),/sealed parts: 0/);
assert.match(await p.evaluate(()=>mode.textContent),/locked/);assert.equal(await p.evaluate(async()=>(await tab.cosmic('hello')).up),false);
await p.reload();await p.waitForFunction(()=>!gate.hidden&&!act.disabled);await p.click('#act');await t.idle();await same();assert(!(await t.text()).includes('carries another'));
// From there it goes on again. The browser that has a desktop keeps its own, and says so.
await t.run('echo more > later.txt');key=await download(t);await ended();await serve();
await p.reload();await p.waitForFunction(()=>!gate.hidden&&!act.disabled);await p.click('#act');await t.idle();await p.waitForFunction(()=>/carries another desktop/.test(document.querySelector('.term').innerText));await t.ctx.close();
t=await fresh('third',{offer:true});await t.p.waitForSelector('#gate input');await t.p.fill('#gate input',key);await t.p.click('#gate button:text("Open without a passkey")');await t.idle();assert.match(await t.run('cat later.txt'),/more/);await t.ctx.close();
// Or it begins empty.
t=await fresh('none',{offer:true});await t.p.click('#gate button:text("Begin with an empty one")');await t.idle();assert(!/later/.test(await t.run('ls')));assert.equal(await secret(t,'openrouter'),'');
// It says once that another is in it.
const hints=async()=>(await t.text()).split('carries another desktop').length-1;await t.p.waitForFunction(()=>/carries another desktop/.test(document.querySelector('.term').innerText));await t.p.waitForFunction(async()=>(await tab.cosmic('secret',{name:'carried'})).value===document.documentElement.dataset.carries);await t.p.reload();await t.idle();await t.p.waitForTimeout(1500);assert(await hints()<=1);await t.ctx.close();
await ended();console.log('good')})().catch(e=>{console.log('ERR',e.stack);served?.kill();process.exit(1)});
