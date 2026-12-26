// An extension that answers for the browser, in each form.
const L=require('./lib.cjs'),assert=require('assert');(async()=>{
 const forms={array:'[...b]',object:'({...b})',string:"btoa(String.fromCharCode(...b)).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=/g,'')",buffer:'b.buffer',view:'new DataView(b.buffer)',buf:"({type:'Buffer',data:[...b]})",short:'b.slice(0,16)',odd:"({value:'x'})"};
 await Promise.all(Object.entries(forms).map(async([n,f])=>{
  const dir=L.dir+'/pk-'+n;require('fs').rmSync(dir,{recursive:true,force:true});
  const {chromium}=require('playwright');const ctx=await chromium.launchPersistentContext(dir,{viewport:{width:900,height:600},executablePath:process.env.CHROME});const p=ctx.pages()[0];
  await p.addInitScript({content:'('+String(()=>{const b=new Uint8Array(32).map((_,i)=>i*7+3);const res=()=>({rawId:new Uint8Array([1,2,3]).buffer,id:'AQID',getClientExtensionResults:()=>({prf:{enabled:true,results:{first:FORMCODE}}})});
   navigator.credentials.create=async()=>res();navigator.credentials.get=async()=>res();PublicKeyCredential.signalUnknownCredential=async x=>{self.signalled=x.credentialId};}).replace('FORMCODE',()=>f)+')()'});
  await p.goto('http://localhost:8090/');const idle=()=>p.waitForFunction(()=>document.querySelector('.term')&&tab.front().idle,null,{timeout:20000});const run=async l=>{await p.locator('.live input').last().fill(l);await p.keyboard.press('Enter');await p.waitForTimeout(100);await idle();};
  await idle();await run('echo kept > n.txt');await run('cosmic lock');const said=(await p.locator('.term').innerText()).split('\n').filter(x=>/Locked|cosmic:/.test(x)).slice(-1)[0];
  let after='';if(/Locked/.test(said)){await p.reload();await p.waitForFunction(()=>!gate.hidden);await p.click('#act');await idle();await run('cat n.txt');after=(await p.locator('.term').innerText()).includes('\nkept');}else{await run('cat n.txt');after=(await p.locator('.term').innerText()).includes('\nkept');}
  const signalled=await p.evaluate(()=>self.signalled);console.log(n,'|',said,'| file there:',after,'| signalled',signalled);await ctx.close();
  // A form with no 32 bytes in it locks nothing, and the browser is told to drop the passkey.
  const bad=n==='short'||n==='odd';assert.match(said,bad?/has a form that this page does not know/:/^Locked\./,n);assert.equal(after,true,n);assert.equal(signalled,bad?'AQID':undefined,n);}));
})().catch(e=>{console.log(e);process.exit(1)});
