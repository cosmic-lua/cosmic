// A sky.svg that takes for ever to draw does not keep a person out; a lock goes on with the story; what is typed stays.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/bad';fs.rmSync(d,{recursive:true,force:true});
let t=await L.open(d,{viewport:{width:1280,height:800},executablePath:process.env.CHROME});t.p.setDefaultTimeout(6000);await t.idle();
const c=await t.ctx.newCDPSession(t.p);await c.send('WebAuthn.enable');await c.send('WebAuthn.addVirtualAuthenticator',{options:{protocol:'ctap2',ctap2Version:'ctap2_1',transport:'internal',hasResidentKey:true,hasUserVerification:true,hasPrf:true,isUserVerified:true,automaticPresenceSimulation:true}});
await t.type('ls');await t.p.waitForSelector('.types >> text=cosmic sky.tl');await t.p.locator('.live input').fill('echo long');await t.p.locator('.types',{hasText:'cosmic sky.tl'}).last().click();assert.equal(await t.p.locator('.live input').inputValue(),'echo long');await t.p.locator('.live input').fill('');
await t.run('mkdir sub');await t.run('cd sub');await t.p.evaluate(()=>tab.kernel.write('hi.tl',new TextEncoder().encode('print("hi there")')));await t.type('edit ../hi.tl');await t.p.getByRole('button',{name:'Run'}).waitFor();await t.p.getByRole('button',{name:'Run'}).dispatchEvent('click');await t.p.waitForFunction(()=>/\nhi there/.test(document.querySelector('.term').innerText));
await t.idle();await t.type('cosmic lock');await t.p.waitForFunction(()=>/Locked\./.test(document.querySelector('.term').innerText),null,{timeout:15000}).catch(async e=>{console.log((await t.text()).slice(-1500));throw e});
await t.idle();await t.type('hint');await t.p.waitForFunction(()=>/lights a star: 1 of/.test(document.querySelector('.term').innerText));
await t.ctx.close();
// Six levels of ten: a million shapes.
fs.rmSync(d,{recursive:true,force:true});let svg='<svg xmlns="http://www.w3.org/2000/svg" width="960" height="520"><defs><circle id="a0" r="200" cx="300" cy="200" opacity=".5"/>';for(let i=1;i<7;i++)svg+=`<g id="a${i}">`+`<use href="#a${i-1}" x="1"/>`.repeat(10)+'</g>';svg+='</defs><use href="#a6"/></svg>';
const limit=(ms,work)=>Promise.race([work.catch(()=>null),new Promise(done=>setTimeout(done,ms,null))]);
// The first start writes it, the second and third may hang on it, and the one after opens and says why.
for(let i=0;i<4;i++){const ctx=await require('playwright').chromium.launchPersistentContext(d,{viewport:{width:1280,height:800},executablePath:process.env.CHROME}),p=ctx.pages()[0];let said=null;
 await limit(9000,(async()=>{await p.goto(process.env.URL??'http://localhost:8090/',{waitUntil:'commit'});await p.waitForSelector('.live input');await p.waitForTimeout(1500);said=await p.evaluate(()=>document.querySelector('.term').innerText);})());
 console.log('start',i,said===null?'hangs':'answers');
 if(i===0)await limit(3000,p.evaluate(svg=>tab.kernel.write('sky.svg',new TextEncoder().encode(svg)),svg)),await new Promise(done=>setTimeout(done,2500));
 else if(said!==null&&/sky\.svg stopped this page/.test(said)){console.log('PASS');process.exit(0)}
 await limit(3000,ctx.close());require('child_process').spawnSync('pkill',['-9','-f',`user-data-dir=${d}`]);await new Promise(done=>setTimeout(done,500));for(const f of ['SingletonLock','SingletonSocket','SingletonCookie'])fs.rmSync(d+'/'+f,{force:true});}
throw new Error('it never opened')})().catch(e=>{console.log('FAIL',e.message);process.exit(1)});
