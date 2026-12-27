// The guide's git section, button by button, against the stand-in for GitHub (see git.cjs).
const L=require('./lib.cjs'),assert=require('assert');(async()=>{const d=L.dir+'/guide';require('fs').rmSync(d,{recursive:true,force:true});
const t=await L.open(d,{viewport:{width:1440,height:860},permissions:['clipboard-read','clipboard-write']});
for(const host of ['api.github.com','raw.githubusercontent.com'])await t.ctx.route(`https://${host}/**`,async route=>{const q=route.request(),h=q.headers(),cors={'access-control-allow-origin':'*','access-control-allow-headers':'*, authorization','access-control-allow-methods':'GET, POST, PATCH'};
 if(q.method()==='OPTIONS')return route.fulfill({status:204,headers:cors});
 const a=await fetch('http://127.0.0.1:8091/',{method:'POST',body:q.postDataBuffer()??'',headers:{'x-method':q.method(),'x-url':q.url().replace(/octocat\/Hello-World|OWNER\/NAME/,'owner/repo'),...(h.authorization?{'x-token':h.authorization}:{})}});
 return route.fulfill({status:a.status,headers:cors,body:Buffer.from(await a.arrayBuffer())});});
await t.ctx.route('https://cosmic-sign-in.cosmic-as.workers.dev/**',route=>route.fulfill({status:200,headers:{'access-control-allow-origin':'*','access-control-allow-headers':'content-type, user-agent'},contentType:'application/json',
 body:JSON.stringify(route.request().url().endsWith('/device/code')?{device_code:'dc1',user_code:'WDJB-MJHT',verification_uri:'https://github.com/login/device',interval:1}:{access_token:'ghu_0123456789abcdefghij',refresh_token:'ghr_1',expires_in:28800})}));
await t.idle();await t.lets('api.github.com','raw.githubusercontent.com');await t.run('open guide');await t.p.waitForTimeout(700);
const by=s=>t.p.locator('.guide button',{hasText:s});
const click=async s=>{const was=(await t.text()).length;await by(s).evaluate(x=>x.click());await t.p.waitForTimeout(200);await t.idle();const said=(await t.text()).slice(was);console.log('###',s,'\n'+said);return said;};
const paste=async s=>{await by(s).evaluate(x=>x.click());await t.p.waitForTimeout(200);assert((await by(/Copied\. Paste it here/).count())>0);await t.p.waitForFunction(()=>![...document.querySelectorAll('.guide button')].some(one=>/^Copied/.test(one.textContent)));const line=await t.p.evaluate(()=>navigator.clipboard.readText());return t.run(line);};
assert.match(await click('Clone a public repository'),/cloned https/);
await by('Sign in to GitHub').evaluate(x=>x.click());await t.p.waitForTimeout(800);await t.idle();console.log((await t.text()).slice(-300));
await paste('Say who commits');
assert((await paste('Clone your repository')).includes('on the new branch from-a-tab'));
await t.run('edit README.md');await t.p.waitForTimeout(500);console.log(await t.p.evaluate(()=>[...document.querySelectorAll('.window,.w')].map(x=>x.innerText.slice(0,60))));
await t.run('echo more >> a.txt');assert((await click('Change a file, with')).includes('+more'));
assert((await paste('Commit it, and open')).includes('/pull/'));
await by('Sign in to GitHub').evaluate(x=>x.scrollIntoView({block:'center'}));
console.log('PASS');await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)});
