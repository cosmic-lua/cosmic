const L=require('./lib.cjs'),{spawn}=require('child_process'),fs=require('fs');const LOCK=process.argv[2]==='lock',d='/tmp/w/d/u'+process.argv[2];
const sp=(...a)=>{const p=spawn(...a);process.on("exit",()=>p.kill());return p};const wait=ms=>new Promise(r=>setTimeout(r,ms));
(async()=>{fs.rmSync(d,{recursive:true,force:true});let s=sp('node',['/tmp/w/serve2.mjs','8090'],{stdio:'ignore'});await wait(700);
const t=await L.open(d);const c=await t.ctx.newCDPSession(t.p);await c.send('WebAuthn.enable');await c.send('WebAuthn.addVirtualAuthenticator',{options:{protocol:'ctap2',ctap2Version:'ctap2_1',transport:'internal',hasResidentKey:true,hasUserVerification:true,hasPrf:true,isUserVerified:true,automaticPresenceSimulation:true}});
await t.idle();await t.run('echo keep > n.txt');console.log('title',await t.p.title());
await t.type(`cosmic tailscale up --login-server http://127.0.0.1:8080 --control-key ${L.key()} --auth-key ${fs.readFileSync('/tmp/w/n/hs/auth','utf8').trim()}`);await t.idle(20000);console.log(await t.who());
if(LOCK){await t.type('cosmic lock');await t.p.waitForFunction(()=>mode.textContent.startsWith('locked'),null,{timeout:15000});await t.idle();}
s.kill();await wait(300);s=sp('node',['/home/user/tab-os/serve.mjs'],{stdio:'ignore',cwd:'/home/user/tab-os'});await wait(700);await t.p.reload();
if(LOCK){await t.p.waitForFunction(()=>!gate.hidden);console.log('gate',await t.who());await t.p.screenshot({path:'u1.png'});await t.p.click('#act');}
await t.idle();console.log('title',await t.p.title());await t.p.waitForFunction(()=>who.className==='up',null,{timeout:15000});console.log(await t.who());await t.run('cat n.txt; cosmic tailscale status');
await t.run('cosmic tailscale up --hostname cosmic');console.log(await t.who());await t.run('cosmic fetch http://notes/');await t.run('cosmic tailscale up');
console.log(L.HS('nodes','list').split('\n').slice(-4).join('\n'));
if(LOCK){await t.run('cosmic unlock');await t.run('cat n.txt');}else{await t.type('cosmic lock');await t.p.waitForFunction(()=>mode.textContent.startsWith('locked'),null,{timeout:15000});await t.idle();await t.run('cat n.txt');}
await t.p.reload();if(!LOCK){await t.p.waitForFunction(()=>!gate.hidden);await t.p.click('#act')}await t.idle();await t.p.waitForFunction(()=>who.className==='up',null,{timeout:15000});await t.run('cat n.txt; whoami');console.log(await t.who());
await t.p.screenshot({path:'u2.png'});await t.ctx.close();s.kill();})().catch(e=>{console.log(e);process.exit(1)})
