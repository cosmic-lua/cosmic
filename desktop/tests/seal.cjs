// The passkey is offered before the first secret is kept, once, and holds no visitor up.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const fresh=async(name,key=true)=>{const d='/tmp/w/d/seal-'+name;fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d,{offer:true});await t.idle();const c=await t.ctx.newCDPSession(t.p);if(key){await c.send('WebAuthn.enable');await c.send('WebAuthn.addVirtualAuthenticator',{options:{protocol:'ctap2',ctap2Version:'ctap2_1',transport:'internal',hasResidentKey:true,hasUserVerification:true,hasPrf:key==='prf',isUserVerified:true,automaticPresenceSimulation:true}});}
 return Object.assign(t,{says:(what,ms=15000)=>t.p.waitForFunction(w=>[...document.querySelectorAll('.term')].at(-1).innerText.includes(w),what,{timeout:ms}),locked:()=>t.p.evaluate(()=>mode.textContent),secret:name=>t.p.evaluate(async name=>(await tab.cosmic('secret',{name})).value,name)});};
const KEY='sk-or-v1-0123456789abcdef';
// Made: the key is written to a sealed store alone.
let t=await fresh('yes','prf');await t.type('cosmic key openrouter');await t.says('Enter makes one');await t.p.keyboard.press('Enter');await t.says('Sealed.');assert.match(await t.locked(),/locked/);await t.says('OpenRouter key (');await t.type(KEY);await t.says('encrypted under your passkey');await t.idle();assert.equal(await t.secret('openrouter'),KEY);
await t.type('cosmic key github');await t.says('GitHub token (');assert.equal((await t.text()).split('Enter makes one').length,2);await t.p.keyboard.press('Control+c');await t.idle();
await t.p.reload();await t.p.waitForFunction(()=>!gate.hidden);await t.p.click('#act');await t.idle();assert.equal(await t.secret('openrouter'),KEY);await t.ctx.close();
// Not wanted: one press, and never again.
t=await fresh('no','prf');await t.type('cosmic key openrouter');await t.says('Enter makes one');await t.p.keyboard.press('n');await t.says('OpenRouter key (');await t.type(KEY);await t.idle();assert.equal(await t.locked(),'');assert.equal(await t.secret('openrouter'),KEY);
await t.p.waitForTimeout(500);await t.p.reload();await t.idle();await t.type('cosmic key github');await t.says('GitHub token (');assert(!(await t.text()).slice(-300).includes('Enter makes one'));await t.p.keyboard.press('Control+c');await t.idle();await t.run('cosmic lock');assert.match(await t.locked(),/locked/);await t.ctx.close();
// A passkey with no PRF: said, and on.
t=await fresh('bare',true);await t.type('cosmic key openrouter');await t.says('Enter makes one');await t.p.keyboard.press('Enter');await t.says('It is not sealed');await t.says('OpenRouter key (');await t.type(KEY);await t.idle();assert.equal(await t.locked(),'');assert.equal(await t.secret('openrouter'),KEY);await t.ctx.close();
// The key given at once, at the question of the passkey, is not lost and not shown.
t=await fresh('paste','prf');await t.type('cosmic key openrouter');await t.says('Enter makes one');await t.type(KEY);await t.says('Kept in this tab');await t.idle();assert(!(await t.text()).includes(KEY));assert.equal(await t.secret('openrouter'),KEY);await t.ctx.close();
// The first words that come by themselves are of the door, within a minute.
t=await fresh('hint');await t.p.evaluate(()=>{const real=Date.now.bind(Date);Date.now=()=>real()+35000});await t.says('close the door',12000);await t.ctx.close();
console.log('good')})().catch(e=>{console.log('ERR',e.stack);process.exit(1)})
