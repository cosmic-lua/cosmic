// A link that brings a key: the passkey is offered with the question, and one that is refused joins nothing.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/link-1';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d,{offer:true}),{p}=t;await t.idle();
const c=await t.ctx.newCDPSession(p);await c.send('WebAuthn.enable');await c.send('WebAuthn.addVirtualAuthenticator',{options:{protocol:'ctap2',ctap2Version:'ctap2_1',transport:'internal',hasResidentKey:true,hasUserVerification:true,hasPrf:true,isUserVerified:true,automaticPresenceSimulation:true}});
await p.goto('about:blank');await p.goto(process.argv[2]||'http://localhost:8090/#auth-key=tskey-auth-bogus&login-server='+encodeURIComponent('http://127.0.0.1:8080'));
await p.waitForSelector('.answers');const w=()=>p.evaluate(()=>[...document.querySelectorAll('.window')].at(-1).innerText);console.log(await w());
await p.evaluate(()=>{const {credentials}=navigator,real=credentials.create.bind(credentials);let first=true;credentials.create=how=>first?(first=false,Promise.reject(new Error('refused'))):real(how)});
await p.bringToFront();await p.click('.answers button:nth-child(2):not([disabled])');await p.waitForFunction(()=>document.body.innerText.includes('has not joined'));console.log(await w());
assert.equal(await p.evaluate(async()=>(await tab.cosmic('hello')).control),'');
await p.click('text=Try the passkey again');await p.waitForFunction(()=>/did not join|This tab is/.test(document.body.innerText)&&(tab.locked()?'locked':'').includes('locked'),null,{timeout:30000});console.log(await w());
await t.ctx.close();console.log('good')})().catch(e=>{console.log('ERR',e.stack);process.exit(1)})
