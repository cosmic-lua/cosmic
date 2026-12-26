// The WireGuard tunnel of the tab, through `cosmic wireguard relay`, with no tailnet. It starts the relay and the far
// end, wireguard.tl, itself; the page is at 8090.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert'),{spawn}=require('child_process'),path=require('path');
const tree=path.join(__dirname,'../..'),d=L.dir+'/wireguard',cosmic=tree+'/bin/cosmic',kids=[];
const until=async(what,ms=30000)=>{for(const end=Date.now()+ms;Date.now()<end;await new Promise(r=>setTimeout(r,100)))if(await what())return;throw new Error('waited in vain: '+what)};
const start=(...words)=>{const kid=spawn(cosmic,words,{cwd:tree});kid.said='';for(const s of [kid.stdout,kid.stderr])s.on('data',b=>{kid.said+=b});kids.push(kid);return kid};
(async()=>{const base=process.env.URL??'http://localhost:8090/',origin=new URL(base).origin,token='relay-token-0123456789abcdef0123456789';
 fs.rmSync(d,{recursive:true,force:true});fs.mkdirSync(d,{recursive:true});fs.writeFileSync(d+'/token',token+'\n',{mode:0o600});
 const far=start('run',__dirname+'/wireguard.tl',d);await until(()=>fs.existsSync(d+'/full.conf')&&fs.existsSync(d+'/home.conf'),60000);
 const relay=(...more)=>start('wireguard','relay','--token-file',d+'/token','--listen','127.0.0.1:1099','--origin',...more);
 let r=relay(origin,'127.0.0.1:51899');await until(()=>/1099/.test(r.said),60000);console.log(r.said);
 const URL_=`--relay=ws://127.0.0.1:1099/`,t=await L.open(d+'/browser'),{p}=t;await p.goto(base+'your/wireguard-client');await t.idle();assert.match(await t.text(),/no program to install/);
 const put=name=>p.evaluate(([n,s])=>tab.kernel.write(n,new TextEncoder().encode(s)),[name,fs.readFileSync(`${d}/${name}`,'utf8')]);
 const count=()=>p.evaluate(()=>document.querySelector('.term').innerText.split("relay's token: ").length);
 // Types `line`, goes on without a passkey where that is asked, and waits for the question of the token.
 const asks=async line=>{const n=await count();await t.type(line);await p.waitForFunction(n=>document.querySelector('.term').innerText.split("relay's token: ").length>n||/goes on without: $/.test(document.querySelector('.term').innerText.trimEnd()+' '),n);if(await count()===n){await p.keyboard.type('n');await p.keyboard.press('Enter');await p.waitForFunction(n=>document.querySelector('.term').innerText.split("relay's token: ").length>n,n);}};
 const up=async(words,typed=token)=>{const was=(await t.text()).length;if(typed===null)await t.type('cosmic wireguard up '+words);else{await asks('cosmic wireguard up '+words);await p.keyboard.type(typed);await p.keyboard.press('Enter');}await t.idle(90000);const said=(await t.text()).slice(was);console.log(said);return said};
 const ways=(...asks)=>p.evaluate(async asks=>{const r=[];for(const [h,a] of asks)r.push(await tab.kernel.route(h,a).catch(e=>e.message));return r.join()},asks);
 assert.match(await t.run('cosmic wireguard status'),/has no tunnel/);assert.match(await t.run('cosmic wireguard up'),/has no tunnel yet/);
 const lets=()=>t.lets('plain 127.0.0.1:1099','plain 127.0.0.1:1098','plain 10.77.0.1:80','plain 10.77.0.1:81','plain nas.home.test:80','plain public.example.com:80');
 await put('home.conf');await put('full.conf');
 // The relay is asked for as any host is, the last one that is named, before its token.
 await t.type('cosmic wireguard up home.conf --relay=wss://ok.example/ --relay ws://127.0.0.1:1099/');await p.waitForSelector('#ask:not([hidden]) .no[aria-disabled=false]');assert.match(await p.innerText('#ask .text'),/Let this tab connect to 127\.0\.0\.1:1099\?/);
 await p.keyboard.press('Control+c');await p.waitForSelector('#ask',{state:'hidden'});await t.idle();await lets();
 assert.match(await t.run('cosmic wireguard up home.conf'),/needs a relay/);assert.match(await t.run('cosmic wireguard up home.conf --relay=ws://evil.example/'),/--relay takes/);
 assert.match(await t.run('cosmic wireguard up nothere.conf '+URL_),/no such file/);
 // A wrong token: told, and nothing is up or wanted.
 assert.match(await up('home.conf '+URL_,'wrong-token-0123456789abcdef01234567'),/relay/);assert.match(await t.run('cosmic wireguard status'),/has no tunnel/);
 await t.type('open log');await p.waitForFunction(()=>[...document.querySelectorAll('.window .ui-text')].some(one=>/took no WebSocket|the connection failed/.test(one.textContent)));
 const quiet=async()=>assert(!(await p.evaluate(()=>document.documentElement.outerHTML)).match(/token\.|relay-token|wrong-token/));await quiet();
 // Up: by address, by the config's own name, and in a window. What else there is goes the browser's way.
 assert.match(await up('home.conf '+URL_),/tunnel is up\.[^]*10\.77\.0\.2[^]*rm home\.conf/);
 assert.match(await t.run('cosmic fetch http://10.77.0.1/one'),/hello from the far side, at \/one/);
 assert.match(await t.run('cosmic fetch http://nas.home.test/two'),/far side, at \/two/);
 assert.match(await t.run('cosmic fetch http://10.77.0.1/large | wc -c'),/4194304/);
 // A machine that speaks first, ten times, and each time hears what is written before the connection ends.
 await p.evaluate(()=>tab.kernel.write('greet.tl',new TextEncoder().encode(`local Net = require("cosmic.net")
for i = 1, 10 do
  local conn <close> = assert(Net.connect(Net.tcp("10.77.0.1", 81)))
  local first, _ = conn:read()
  assert(conn:write("round " .. tostring(i) .. "\\n"))
  local said, _ = conn:read()
  print(first == "welcome\\n", if said is string then said else "nothing" end)
end`)));
 {const said=await t.run('cosmic greet.tl');assert.equal(said.split(/true\s+you said round \d+/).length,11,said);}
 assert.equal(await ways(['10.77.0.1',false],['nas.home.test',false],['nas.home.test',true],['elsewhere.example.com',false],['elsewhere.example.com',true]),'node,node,node,browser,browser');
 await p.evaluate(()=>{tab.browse('nas.home.test/three')});await until(()=>p.frames().some(f=>f.parentFrame()));await p.waitForTimeout(2500);
 assert.match(await p.frames().filter(f=>f.parentFrame()).at(-1).evaluate(()=>document.body.innerText),/far side, at \/three/);await p.screenshot({path:d+'/site.png'});
 // A yes for a site is none for where that site leads, and the question goes with where it came from; what the person types goes there.
 await t.run('cosmic hosts forget');
 const last=()=>p.frames().filter(f=>f.parentFrame()).at(-1)?.evaluate(()=>document.body.innerText).catch(()=>''),away=async()=>{await p.evaluate(()=>{tab.desk.browse('http://nas.home.test/away')});await p.waitForSelector('#ask:not([hidden]) .yes[aria-disabled=false]');assert.match(await p.locator('#ask .text').innerText(),/connect to 10\.77\.0\.1:80\?/);assert(!far.said.includes('/moved'));};
 await away();await p.locator('.window.front .tools input').fill('http://nas.home.test/three');await p.locator('.window.front .tools input').press('Enter');await until(async()=>/at \/three/.test(await last()));assert(await p.locator('#ask').isHidden(),'the question went');await p.locator('.window.front .close').click();
 await away();await p.click('#ask .no');await until(async()=>/did not let the page/.test(await last()));await p.locator('.window.front .close').click();
 await away();await p.click('#ask .yes');await until(async()=>/at \/moved/.test(await last()));await p.locator('.window.front .close').click();
 await t.run('cosmic hosts forget');await p.evaluate(()=>{tab.browse('http://nas.home.test/away')});await until(async()=>/at \/moved/.test(await last()));assert(await p.locator('#ask').isHidden());await p.locator('.window.front .close').click();await lets();
 assert.match(await t.run('cosmic wireguard status'),/last handshake/);
 // An up that fails changes nothing: the tunnel stays, and what is kept of it.
 assert.match(await up(URL_,'wrong-token-0123456789abcdef01234567'),/took no WebSocket/);assert.match(await t.run('cosmic fetch http://10.77.0.1/kept'),/at \/kept/);
 // One that Ctrl-C gave up does not end, or replace, the next: port 1098 takes a connection and says nothing.
 const mute=require('net').createServer(()=>{}).listen(1098,'127.0.0.1');
 await asks('cosmic wireguard up full.conf --relay=ws://127.0.0.1:1098/');await p.keyboard.type(token);await p.keyboard.press('Enter');await p.waitForTimeout(1000);await p.keyboard.press('Control+c');await t.idle();
 assert.match(await up('home.conf '+URL_),/tunnel is up/);await p.waitForTimeout(16000);mute.close();assert.match(await t.run('cosmic wireguard status'),/tunnel is up/);assert.match(await t.run('cosmic fetch http://10.77.0.1/still'),/at \/still/);
 // No program reads the config or the token.
 const token_=token,key=/PrivateKey = (\S+)/.exec(fs.readFileSync(d+'/home.conf','utf8'))[1];await t.run('rm home.conf');
 assert(!JSON.stringify(await p.evaluate(async()=>[await tab.cosmic('hello'),await tab.cosmic('files'),document.documentElement.outerHTML,{...localStorage}])).match(new RegExp([token_,key.replace(/[+/=]/g,'\\$&')].join('|'))));
 // It comes up again with the page, and after the relay went away and came back.
 await p.reload();await t.idle();await until(()=>p.evaluate(async()=>(await tab.cosmic('hello')).tunnel.up));assert.match(await t.run('cosmic fetch http://nas.home.test/four'),/at \/four/);
 await until(()=>p.frames().some(f=>f.parentFrame()));assert.equal(await ways(['nas.home.test.',true]),'node');
 r.kill();await p.waitForTimeout(1500);r=relay(origin,'127.0.0.1:51899');await until(()=>/1099/.test(r.said),60000);
 await until(async()=>/at \/five/.test(await t.run('cosmic fetch http://10.77.0.1/five')),60000);
 // Down: nothing reaches the far side; up again with no words.
 assert.match(await t.run('cosmic wireguard down'),/is down/);assert.doesNotMatch(await t.run('cosmic fetch http://10.77.0.1/six'),/far side/);assert.match(await up('',null),/tunnel is up/);
 // Everything through it: a public name too, though not an agent's. While the relay is away, nothing goes another way.
 assert.match(await up('full.conf '+URL_),/every site is now reached/);await lets();assert.match(await t.run('cosmic fetch http://public.example.com/seven'),/at \/seven/);
 assert.equal(await ways(['public.example.com',false],['public.example.com',true],['elsewhere.example.com',false]),'node,browser,node');
 await p.evaluate(()=>{tab.browse('nas.home.test/typed it')});await p.waitForTimeout(2500);assert.match(await p.frames().filter(f=>f.parentFrame()).at(-1).evaluate(()=>document.body.innerText),/at \/typed%20it/);
 r.kill();await p.waitForTimeout(500);await p.reload();await t.idle();
 assert.equal(await ways(['nas.home.test',true]),'node'); // For an agent that is a refusal, and no question to the public DNS.
 assert.equal(await ways(['public.example.com',false],['public.example.com',true]),'node,browser');assert.match(await t.run('cosmic fetch http://public.example.com/eight',90000),/tunnel|not up|relay/);
 assert.match(await t.run('cosmic wireguard status'),/not up/);
 assert.match(await up('',null),/took no WebSocket/);await t.type('open log');await p.waitForTimeout(2000);await quiet();
 // The relay comes back, and with no word the tunnel and the window of its site do.
 r=relay(origin,'127.0.0.1:51899');await until(async()=>/at \/back/.test(await t.run('cosmic fetch http://public.example.com/back')),70000);await until(()=>p.frames().some(f=>f.parentFrame()));
 assert.match(await t.run('cosmic wireguard down --forget'),/erased/);assert(!p.frames().some(f=>f.parentFrame()));r.kill();await p.waitForTimeout(500);assert.match(await t.run('cosmic wireguard status'),/has no tunnel/);assert.equal(await ways(['public.example.com',false]),'browser');
 // A page that the relay does not name.
 await lets();
 r=relay('https://other.example','127.0.0.1:51899');await until(()=>/1099/.test(r.said),60000);assert.match(await up('full.conf '+URL_),/--origin=/);assert.match(r.said,/origin/);
 console.log(r.said.slice(-300));assert(!(r.said+far.said).includes(token));console.log('PASS');
 await t.ctx.close();for(const kid of kids)kid.kill('SIGKILL')})().catch(e=>{console.log(e,kids.map(k=>k.said.slice(-600)));for(const kid of kids)kid.kill('SIGKILL');process.exit(1)});
