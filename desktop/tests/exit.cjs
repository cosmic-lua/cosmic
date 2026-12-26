// run.mjs: by hand
// The exit node and the link that joins, beside .github/scripts/tailnet-interop.sh with a site at example.com that only
// its exit node, gopeer, reaches. AUTH is a key of that tailnet, CA the site's certificate authority, a file.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');
(async()=>{const d=L.dir+'/exit',base=process.env.URL??'http://localhost:8090/',{AUTH}=process.env,ckey=L.key();fs.rmSync(d,{recursive:true,force:true});
 const address=(more='')=>`${base}#auth-key=${AUTH}&login-server=http://127.0.0.1:8080&control-key=${ckey}${more}`;
 const t=await L.open(d),{p}=t;await t.idle();
 await p.evaluate(ca=>{localStorage['tab-os.test-ca']=ca},fs.readFileSync(process.env.CA,'utf8'));await p.goto('about:blank');await p.goto(address());await t.idle();
 const said=()=>p.evaluate(()=>[...document.querySelectorAll('.window')].find(w=>/Join a tailnet/.test(w.querySelector('h2').textContent))?.innerText??'');
 const join=p.locator('.answers button').last(),no=p.locator('.answers button').first(),press=b=>b.evaluate(b=>b.click()),shut=()=>press(p.locator('.window:not(:has(.term)) .close').first()); // tab.front(), of idle, puts the terminal in front.
 // Asked, not joined, and the key is nowhere.
 await join.waitFor();assert.equal(p.url(),base);assert.match(await said(),/that 127\.0\.0\.1:8080 controls/);
 assert(!/^Join/.test(await p.evaluate(()=>document.activeElement.textContent)));assert(await join.isDisabled());
 await p.screenshot({path:L.dir+'/ask.png'});await press(no);await p.waitForTimeout(2500);
 const nowhere=async()=>p.evaluate(async key=>{const s=JSON.stringify([location.href,document.documentElement.outerHTML,{...localStorage},history.state,(await tab.cosmic('secret',{name:'desk'})).value]);return !s.includes(key)},AUTH);
 assert(await nowhere());assert.match(await t.run('cosmic desktop status'),/tailnet +off/);
 // One question at a time, and none answered by a click that was on its way.
 await p.evaluate(k=>{location.hash='auth-key='+k},AUTH);await join.waitFor();await p.evaluate(h=>{location.hash=h},`#auth-key=${AUTH}&login-server=https://evil.example`);await p.waitForTimeout(1300);
 assert(!(await said()).includes('evil'));assert.equal(p.url(),base);assert(!await join.isDisabled());await p.evaluate(()=>dispatchEvent(new Event('focus')));assert(await join.isDisabled());await press(no);
 // Given up before the control server told its key: no join follows.
 await p.route('**/key?v=151',async r=>{await p.waitForTimeout(1500);await r.fulfill({headers:{'access-control-allow-origin':'*'},json:{publicKey:ckey}})});
 await p.evaluate(h=>{location.hash=h},`#auth-key=${AUTH}&login-server=http://127.0.0.1:8080`);await join.waitFor();await p.waitForTimeout(1200);await press(join);await p.waitForTimeout(300);
 await p.evaluate(()=>[...document.querySelectorAll('.window')].find(w=>/Join a tailnet/.test(w.querySelector('h2').textContent)).querySelector('.close').click());await p.waitForTimeout(4000);
 assert.equal(await p.evaluate(async()=>(await tab.cosmic("hello")).control),'');assert.match(await t.run('cosmic desktop status'),/tailnet +off/);await p.unroute('**/key?v=151');
 // What is no such link.
 for(const [hash,why] of [['#auth-key=a b','its key is no key'],[`#auth-key=${AUTH}&login-server=http://evil.example`,'no https address'],[`#auth-key=${AUTH}&login-server=https://a.example/x`,'no https address'],[`#x&auth-key=${AUTH}&control-key=1`,'is no key']]){
  await p.evaluate(h=>{location.hash=h},hash);await p.waitForTimeout(300);assert((await said()).includes(why),hash+': '+await said());assert.equal(p.url(),base);await shut();await p.waitForTimeout(100);}
 // Tailscale's own.
 await p.evaluate(k=>{location.hash='auth-key='+k},AUTH);await join.waitFor();assert.match(await said(),/does not say whose tailnet/);await press(no);
 // A used-up or wrong key: told, and not shown.
 await p.evaluate(u=>{location.hash=u},new URL(address()).hash.replace(AUTH,'hskey-auth-wrongwrongwrong'));await p.waitForTimeout(1300);await press(join);await p.waitForFunction(()=>/did not join/.test(document.body.innerText),null,{timeout:30000});console.log((await said()).slice(-200));assert(!(await said()).includes('wrongwrong'));await shut();
 // Joined.
 await p.evaluate(u=>{location.hash=u},new URL(address()).hash);await p.waitForTimeout(1300);await press(join);await p.waitForFunction(()=>/This tab is cosmic/.test(document.body.innerText),null,{timeout:40000});console.log(await t.who());assert(await nowhere());
 await p.evaluate(u=>{location.hash=u},new URL(address()).hash);await p.waitForTimeout(500);assert.match(await said(),/already/);
 for(const w=p.locator('.window:not(:has(.term)) .close');await w.count();)await w.first().evaluate(b=>b.click());
 // No exit node: the browser refuses the site to the page. With one it is read, in a program and in a window.
 const site='https://example.com/one';await t.lets('example.com','plain example.com:80','nothere.example.org');
 assert.match(await t.run('cosmic fetch '+site),/did not reach it/);
 assert.match(await t.run('cosmic tailscale status'),/gopeer.*offers exit node/);
 assert.match(await t.run('cosmic tailscale up --exit-node derppeer'),/is no exit node/);
 assert.match(await t.run('cosmic tailscale up --exit-node gopeer'),/sites go through the exit node gopeer/);
 assert.match(await t.run('cosmic fetch '+site),/the public page of example\.com\/one/);
 assert.match(await t.run('cosmic fetch http://example.com/'),/the public page/);
 assert.match(await t.run('cosmic fetch http://gopeer/'),/hello from gopeer/);
 assert.match(await t.run('cosmic fetch https://nothere.example.org/'),/finds no address/);
 assert.match(await t.run('cosmic tailscale status'),/gopeer(?!.*offers).*exit node/); assert.match(await t.run('cosmic tailscale ping gopeer'),/pong from 100\.\S+ via .* in [\d.]+ms/); assert.match(await t.run('cosmic tailscale whois gopeer --json'),/"stable_id"/);
 // An agent's programs have the browser's way alone.
 const ways=await p.evaluate(async()=>{const r=[];for(const [h,a] of [['example.com',false],['example.com',true],['gopeer',true],['openrouter.ai',false]])r.push(await tab.kernel.route(h,a));return r.join()});assert.equal(ways,'node,browser,node,browser');
 await p.evaluate(()=>{tab.browse('example.com/three')});const frame=()=>p.frames().filter(f=>f.parentFrame()).at(-1);
 await p.waitForTimeout(2500);await p.screenshot({path:L.dir+'/site.png'});assert.match(await frame().evaluate(()=>document.body.innerText),/public page of example\.com\/three script ran/);await p.screenshot({path:L.dir+'/site.png'});
 await frame().evaluate(()=>document.getElementById('a').click());await p.waitForTimeout(2500);await p.screenshot({path:L.dir+'/site.png'});assert.match(await frame().evaluate(()=>document.body.innerText),/other\.example\.com\/two/);assert.equal(t.ctx.pages().length,1);
 // Another name for the machine leaves no other way meanwhile.
 await p.evaluate(()=>{self.ways=new Set();self.asks=setInterval(async()=>ways.add(await tab.kernel.route('example.com')),15)});await t.run('cosmic tailscale up --hostname other');
 assert.equal(await p.evaluate(()=>{clearInterval(asks);return [...ways].join()}),'node');
 // Kept over a reload, with no other way meanwhile, and ended.
 await p.reload();await t.idle();for(let i=0;i<5;i++)assert.equal(await p.evaluate(()=>tab.kernel.route('example.com')),'node');await t.joined();assert.match(await t.run('cosmic fetch '+site),/the public page of example\.com\/one/);
 await t.run('cosmic tailscale up --exit-node=');assert.match(await t.run('cosmic fetch '+site),/did not reach it/);
 // What was open on this tailnet is not asked of the next.
 const old=await p.evaluate(async()=>(await tab.cosmic('secret',{name:'suffix'})).value);assert(old); await p.evaluate(()=>{tab.browse('http://gopeer/secret-path')});await p.waitForTimeout(1500);await t.run('cosmic tailscale logout');
 assert.equal(await p.evaluate(async old=>[document.querySelectorAll('.window iframe').length,await tab.kernel.route('x.'+old),(await tab.cosmic('secret',{name:'suffix'})).value,(await tab.cosmic('secret',{name:'desk'})).value.includes('gopeer/secret')].join(),old),'0,browser,,false');
 await t.ctx.close();console.log('all well')})().catch(e=>{console.log(e);process.exit(1)});
