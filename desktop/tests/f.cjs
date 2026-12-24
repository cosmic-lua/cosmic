const L=require('./lib.cjs');(async()=>{
 require('fs').rmSync('/tmp/w/d/p2',{recursive:true,force:true});
 const boot=async(url)=>{const t=await L.open('/tmp/w/d/p2');const c=await t.ctx.newCDPSession(t.p);await c.send('WebAuthn.enable');const {authenticatorId}=await c.send('WebAuthn.addVirtualAuthenticator',{options:{protocol:'ctap2',ctap2Version:'ctap2_1',transport:'internal',hasResidentKey:true,hasUserVerification:true,hasPrf:true,isUserVerified:true,automaticPresenceSimulation:true}});t.cdp=c;t.auth=authenticatorId;return t;};
 let t=await boot();await t.idle();const pools=()=>t.p.evaluate(async()=>{const r=await navigator.storage.getDirectory(),n=[];for await(const [k] of r.entries())n.push(k);return n.join()+' '+JSON.stringify(localStorage)});
 await t.run('echo a secret note > note.txt');await t.run('echo kept > .root/x');
 await t.type(`cosmic tailscale up --hostname lock --login-server http://127.0.0.1:8080 --control-key ${L.key()} --auth-key ${require('fs').readFileSync('/tmp/w/n/hs/auth','utf8').trim()}`);await t.idle(20000);console.log(await t.who());
 await t.run('cosmic lock');console.log(await t.who(),await pools());await t.run('cat note.txt .root/x; ls');await t.run('cosmic lock');
 await t.p.waitForFunction(()=>who.className==='up',null,{timeout:10000});console.log(await t.who());
 const creds=await t.cdp.send('WebAuthn.getCredentials',{authenticatorId:t.auth});
 await t.p.reload();await t.p.waitForFunction(()=>!gate.hidden);console.log(await t.who());await t.p.screenshot({path:'s6.png'});await t.p.click('#act');await t.idle(20000);console.log(await t.who());await t.run('cat note.txt');
 await t.p.waitForFunction(()=>who.className==='up',null,{timeout:10000});console.log(await t.who());
 await t.run('cosmic unlock');console.log(await t.who(),await pools());await t.run('cat note.txt');
 await t.p.reload();await t.idle();await t.run('cat note.txt');
 await t.type('cosmic erase');await t.p.waitForTimeout(300);await t.type('yes');await t.p.waitForTimeout(2500);await t.idle();await t.run('ls');console.log(await t.who(),await pools());
 await t.ctx.close();})().catch(e=>{console.log(e);process.exit(1)})
