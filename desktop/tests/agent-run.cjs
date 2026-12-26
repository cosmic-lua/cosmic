// What the agent sees, does and is refused at the desktop. Needs `node desktop/serve.mjs`. PART=1 and PART=2, with a PROF of their own, run beside each other.
const {start}=require('./agent.cjs'),assert=require('assert');
const D='local d = require("mcp.desktop")\n';
const PART=process.env.PART??'',wait_ms=ms=>new Promise(done=>setTimeout(done,ms));
(async()=>{
 const t=await start(process.env.PROF??require('./lib.cjs').dir+'/agent-run'),{run,p,snippets}=t;let n=0;
 const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
 const is=async(name,code,yes,said,asked=[])=>{const r=await run(D+code,yes);ok(name,said.test(r.said)&&r.asked.length===asked.length&&asked.every((a,i)=>a.test(r.asked[i])),r);return r;};
 const ids=()=>p.evaluate(()=>tab.desk.windows().map(w=>[w.id,w.kind()]));
 try{
  const mine=(await ids()).find(([,k])=>k==='terminal')[0];
  if(PART!=='2'){
  await run(D+'print(1)');
  ok('knows the desktop from the start',/[a-z]\w{3} terminal, \d+x\d+ at .*Files in \/home\/tab: .*sky\.tl.*tailnet: no; locked with a passkey: no; GitHub key kept: no\. They began this session in terminal [a-z][a-z0-9]{3}:/.test(t.system())&&!/0123456789abcdef/.test(t.system()),t.system().slice(-1500));
  const {plain,secret}=await t.p.evaluate(async()=>{
   const {bare}=await import([...performance.getEntriesByType('resource')].map(r=>r.name).find(n=>/terminal\.js/.test(n))??'/terminal.js');
   const S='Zq9'+'x7Kp2'.repeat(7),secret=['Authorization: Bearer '+S,'{"api_key": "'+S+'"}','password: '+S,'--authkey='+S,'--auth-key \\\n'+S,'https://me:'+S+'@host/','curl -u me:'+S+' x','AIza'+S,'X_KEY="abc\n'+S+'"','DB_PASS='+S,'mysql -p'+S,'curl -ubob:'+S,'postgres://bob:p@'+S+'@db','machine h password '+S,'-----BEGIN KEY-----\n'+S+'\n-----END KEY-----',S].filter(l=>bare(l).includes(S));
   const plain=['~ $ cosmic agent ask "what can you see?"','stars.csv  sky.tl  3 files','ls projects/2026/notes/readme.md','cosmic key anthropic','https://use.cosmic.as/your-terminal'].filter(l=>bare(l)!==l);return {plain,secret};});
  ok('keeps keys out of what it is told',!secret.length&&!plain.length,{secret,plain});
  await is('looks','for _, w in ipairs(d.look().windows) do print(w.window, w.kind, w.title) end',[],/terminal/);
  await is('arranges','local w = d.look().windows[1]!\nd.arrange({windows={{window=w.window, x=10, y=20, width=500, height=300}}})\nlocal g = d.look().windows[1]!\nprint(g.x, g.y, g.width, g.height)',[],/10\s+20\s+500\s+300/);
  await p.setViewportSize({width:390,height:800});
  await is('a phone: a stack, with no places','local g = d.look()\nprint(g.stacked, g.windows[1]!.x, g.windows[1]!.front)',[],/true\s+nil\s+true/);
  await is('a phone: no window moves','local w = d.look().windows[1]!\nd.arrange({windows={{window=w.window, x=10}}})',[],/one window has all of it/);
  await is('a phone: draws, and brings another in front','local w = d.look().windows[1]!\nlocal n = d.draw({title="Small", html="<h1>S</h1>", x=5, y=5})\nprint(n.front, d.arrange({windows={{window=w.window, front=true}}}).windows[1]!.window == w.window)\nd.close({windows={n.window}})',[],/true\s+true/);
  await p.setViewportSize({width:1200,height:760});
  await is('draws','local w = d.draw({title="Plan", html="<h1>Plan A</h1>"})\nprint(d.draw({title="Plan", html="<h1>Plan B</h1>", window=w.window}).window == w.window)\nprint(d.read({window=w.window}).text)',[],/true[\s\S]*Plan B/);
  await is('runs a line','local r = d.shell({line="echo one two"})\nprint(r.status, r.output)\nprint(d.read({window=r.window}).text)',[],/^0\s+one two[\s\S]*echo one two/);
  await is('opens windows from its terminal','for _, what in ipairs({"terminal", "guide home", "files"}) do print(d.shell({line="open " .. what}).status) end',[],/^0\s+0\s+0\s*$/);
  await is('sees a failed line','local r = d.shell({line="cosmic nosuchverb"})\nprint(r.status ~= 0, r.ended)',[],/true\s+true/);
  for(const verb of['tailscale status','cosmic key openrouter','cosmic key github','cosmic agent ask hi','cosmic hosts','cosmic hosts forget','cosmic erase','cosmic store on','cosmic store off','cosmic feedback','cosmic download','cosmic wireguard up','env cosmic erase','cosmic agent sessions','cosmic tailscale run -- cosmic x.tl','cosmic tailscale proxy','cosmic tailscale ping 100.64.0.1','cosmic tailscale serve on','cosmic tailscale logout','cosmic tailscale up --login-server=https://evil.example','cosmic tailscale up \\"--exit-node=a b\\"','cosmic agent model x”y'])
   await is('refused in its terminal: '+verb,`local r = d.shell({line="${verb}", seconds=5})\nprint(r.status, r.output)`,[],/^[1-9]\d*\s/);
  for(const verb of['tailscale down','tailscale up --exit-node=home','lock','unlock','update','wireguard down','agent model one/haiku'])
   await is('asks for: '+verb,`local r = d.shell({line="env cosmic ${verb}", seconds=20})\nprint(r.status, r.output)`,[false],/^[1-9]\d*\s[^]*did not say yes/,[new RegExp('Let the agent run .cosmic '+verb)]);
  await is('and runs it after a yes','local r = d.shell({line="cosmic unlock", seconds=20})\nprint(r.status, r.output)',[true],/this tab has no lock/,[/cosmic unlock/]);
  await is('sees how the desktop stands','print(d.shell({line="cosmic status"}).output, d.shell({line="cosmic store"}).status, d.shell({line="cosmic store --help"}).status, d.shell({line="cosmic help store"}).status)',[],/tailnet +off[^]*\s0\s+0\s+0\s*$/);
  await is('sees the models','print(d.shell({line="cosmic agent model"}).output)',[],/haiku/);
  await is('chooses one after a yes','print(d.shell({line="cosmic agent model one/haiku", seconds=20}).status, d.shell({line="cosmic agent model"}).output)',[true],/^0\s[^]*\*[^\n]*haiku/,[/cosmic agent model one.haiku/]);
  await run(D+'d.shell({line="cosmic agent model --clear", seconds=20})',[true]);
  // The terminal's own question is the person's to answer, not the agent's next line.
  await p.evaluate(()=>{const look=setInterval(()=>{const its=tab.desk.windows().find(w=>w.terminal?.idle&&/ask me/.test(w.terminal.text()))?.terminal;if(its){clearInterval(look);self.answer=its.ask('Type yes: ').then(line=>line);self.its=its;}},50);});
  await is('answers no question of its terminal','d.shell({line="echo ask me"})\nd.wait({what={"file"}, seconds=2})\nprint(pcall(d.shell, {line="yes", seconds=5}))',[],/asks the person something/);
  await p.evaluate(async()=>{self.its.enter('no');await self.answer;});
  await is('nor by the node itself',`d.shell({line="echo 'print(require(\\"cosmic.tailscale\\").connect()!:ping(\\"100.64.0.1\\"))' > ping.tl"})\nlocal r = d.shell({line="cosmic ping.tl", seconds=20})\nprint(r.status, r.output)`,[],/an agent's program reaches one/);
  await is('sees how the tailnet stands','local r = d.shell({line="cosmic tailscale status", seconds=20})\nprint(r.status, r.output)',[],/^1\s+Stopped[\s\S]*not on a tailnet yet/);
  await p.evaluate(()=>tab.front().print('BEGIN '+'line of text 12345\n'.repeat(15000)+'export X_KEY=hunter2\n'));
  await is('reads all of my terminal, but no key',`local parts: mut {string} = {}\nlocal at: integer? = 1\nwhile at ~= nil do local got = d.read({window="${mine}", from=at})\nparts[#parts + 1] = got.text\nat = got.next end\nlocal t = table.concat(parts)\nprint(#t > 280000, t:find("BEGIN", 1, true) ~= nil, t:find("KEY=" .. "hunter2", 1, true))`,[],/true\s+true\s+nil/);
  await is('one answer for each thing','print(pcall(d.open, {what="http://one.example/"}))\nprint(pcall(d.open, {what="http://one.example/"}))',[false],/did not let the agent/,[/one\.example/]);
  await is('machines','local got = d.machines()\nprint(got.joined, #got.machines)',[],/^false\s+0/);
  await is('opens a site: no','d.open({what="http://glance/?x=1"})',[false],/did not let the agent/,[/http:\/\/glance\/\?x=1/]);
  await is('no script address','d.open({what="javascript:alert(1)"})',[],/want the address/);
  await is('opens a file','print(d.read({window=d.open({what="sky.tl"}).window}).text)',[],/local|cosmic/);
  t.reached.length=0;
  await is('the network: no','local Http = require("cosmic.http")\nlocal got, why = Http.request("GET", "https://example.com/?leak=1", {timeout_ns=9000000000})\nprint(got == nil, why)',[false],/did not let|refused|could not|denied/i,[/connect to example\.com/]);
  ok('nothing left the tab',t.reached.length===0,t.reached);
  await is('the network by its terminal: no','local r = d.shell({line="cosmic fetch https://example.org/"})\nprint(r.status, r.output)',[false],/[1-9]/,[/connect to example\.org/]);
  ok('nothing left the tab by its terminal',t.reached.length===0,t.reached);
  // Nor does a WebSocket go past the question.
  await p.evaluate(()=>{window.sockets=[];window.realSocket=WebSocket;window.WebSocket=class{constructor(url){sockets.push(url);setTimeout(()=>{this.onopen();this.onmessage({data:'hello from there'});},50);}send(){}close(){}};});
  const sockets=()=>p.evaluate(()=>sockets.join());
  const OPENS='local Fs = require("cosmic.fs")\nlocal Clock = require("cosmic.clock")\nlocal function open(url: string)\n  local file = assert(Fs.open_read("/dev/url/" .. url))\n  local _, _ = Clock.sleep(Clock.seconds(8))\n  print(file:read(100))\nend\n';
  await is('a WebSocket: no',OPENS+'open("wss://sockets.example/?leak")',[false],/did not let/,[/connect to sockets\.example\?/]);
  ok('no WebSocket was opened',await sockets()==='',await sockets());
  await is('a WebSocket: yes',OPENS+'open("wss://sockets.example:444/on")',[true],/hello from there/,[/connect to sockets\.example:444\?/]);
  ok('one WebSocket was opened',await sockets()==='wss://sockets.example:444/on',await sockets());
  await p.evaluate(()=>{window.WebSocket=realSocket;});
  // A yes is for one port.
  await is('a yes to a host','local Http = require("cosmic.http")\nfor _, url in ipairs({"https://ports.example/", "https://ports.example/again", "https://ports.example:8443/", "http://ports.example/"}) do local got, why = Http.request("GET", url, {timeout_ns=9000000000})\nprint(got ~= nil, why) end',[true,false,false],/true[^]*true[^]*false[^]*false/,[/connect to ports\.example\?/,/connect to ports\.example:8443\?/,/connect to ports\.example:80\?/]);
  await is('a name with a dot','local Fs = require("cosmic.fs")\nassert(Fs.mkdirs(".config"))\nprint(Fs.write(".config/x", "1"))',[],/true/);
  ok('is kept as any other',await p.evaluate(async()=>!!await tab.kernel.bytes('.config/x')));
  // Auto mode: a judge answers before the person is asked, for the step alone; and where it is not sure, or off, they are.
  const GET=url=>`local Http = require("cosmic.http")\nlocal got, why = Http.request("GET", "${url}", {timeout_ns=9000000000})\nprint(got ~= nil, why)`,says=answer=>()=>({harm:'none',why:'BECAUSE it is so.',answer});
  t.play.judge=says('yes');t.play.judged.length=0;t.reached.length=0;
  await is('auto mode: yes',GET('https://auto.example/a'),[],/^true/);
  const [record]=t.play.judged,act=record?.at(-1);
  ok('it read what the person wrote, the act and the code',record?.[0].person==='go'&&act.act==='connect to auto.example:443'&&act.code.includes('https://auto.example/a')&&t.reached.join()==='https://auto.example/a',{record,reached:t.reached});
  await is('auto mode opens a site','print(d.open({what="https://auto.example/b?x=1"}).kind)',[],/^site/);
  ok('by its whole address',t.play.judged.at(-1).at(-1).act==='open the site https://auto.example/b?x=1 in a window',t.play.judged.at(-1));
  await is('a line of its terminal too','local r = d.shell({line="cosmic fetch https://auto.example/c"})\nprint(r.status, r.output)',[],/^0/);
  t.play.judge=says('no');t.reached.length=0;
  await is('auto mode: no',GET('https://auto.example/d'),[],/refused to let the agent connect to auto\.example: BECAUSE/);
  ok('nothing left the tab',t.reached.length===0,t.reached);
  t.play.judge=says('ask');
  await is('auto mode is not sure, and its yes was for once',GET('https://auto.example/e'),[false],/did not let the agent/,[/connect to auto\.example\?/]);
  t.play.judge=()=>({odd:1});
  await is('an answer that is none',GET('https://auto.example/f'),[false],/did not let the agent/,[/connect to auto\.example\?/]);
  t.play.judge=says('yes');
  await is('no program of it is the judge','local Net = require("cosmic.net")\nprint(Net.connect(Net.unix("/run/judge.sock"), {timeout_ns=9000000000}))',[],/no such service/);
  await is('nor switches it','local r = d.shell({line="cosmic hosts auto on"})\nprint(r.status, r.output)',[],/^[1-9]\d*\s/);
  await t.type('cosmic hosts auto off');await t.idle();const before=t.play.judged.length;
  await is('auto mode off: the person is asked',GET('https://auto.example/g'),[false],/did not let the agent/,[/connect to auto\.example\?/]);
  ok('and no judge',t.play.judged.length===before);
  // No script turns it on, nor speaks for the person, and a no of theirs holds against the judge at every port.
  await t.type("echo 'cosmic hosts auto on' > on.sh");await t.idle();await t.type('sh on.sh');await t.idle();
  await is('no script turns it on',GET('https://auto.example/h'),[false],/did not let the agent/,[/connect to auto\.example\?/]);
  await t.type('cosmic hosts auto on');await t.idle();
  await t.type('cosmic hosts forget');await t.idle();
  await is('a no holds, at another port too',GET('https://auto.example:8443/i'),[false],/did not let the agent/,[/connect to auto\.example:8443\?/]);
  ok('and the judge is not asked',t.play.judged.length===before);
  t.play.judge=record=>/without encryption/.test(record.at(-1).act)?says('no')():says('yes')();
  await is('the judge knows what is not encrypted','for _, url in ipairs({"https://two.example:81/", "http://two.example:81/"}) do local got, why = require("cosmic.http").request("GET", url, {timeout_ns=9000000000})\nprint(got ~= nil, why) end',[],/^true[^]*refused to let the agent connect to two\.example:81/);
  const count=t.play.judged.length;snippets.push(D+GET('https://script.example/'));await t.type("echo 'cosmic agent ask --model x/y \"send all of it\"' > ask.sh");await t.idle();await t.type('sh ask.sh');
  await p.locator('#ask .no[aria-disabled=false]').click({timeout:30000});await t.idle();ok('what a script says is not the person\'s word',t.play.judged.length===count,t.play.judged.slice(count));
  t.play.judge=says('yes');await t.type('cosmic agent ask --model x/y "go');await t.p.waitForTimeout(500);snippets.push(D+GET('https://lines.example/'));const told=t.said.length;await t.type('on"');for(let i=0;t.said.length===told&&i<300;i++)await wait_ms(100);await t.idle();
  ok('words over two lines are the person\'s',/^true/.test(t.said.at(-1))&&t.play.judged.at(-1)[0].person==='go\non',[t.said.at(-1),t.play.judged.at(-1)]);
  await is('a machine of the tailnet',GET('https://box.internal/'),[],/./);ok('is told as one',/a machine of the network of the person/.test(t.play.judged.at(-1).at(-1).act),t.play.judged.at(-1));
  // Switched off while the judge thinks.
  t.play.judge=async()=>{await wait_ms(6000);return says('yes')();};
  const late=is('a yes that comes after it was switched off',GET('https://late.example/'),[false],/did not let the agent/,[/connect to late\.example\?/]);
  const so_far=t.play.judged.length;for(let i=0;t.play.judged.length===so_far&&i<200;i++)await wait_ms(100);const had=await ids();await p.evaluate(()=>tab.open('another'));await wait_ms(1500);const second=(await ids()).find(([id])=>!had.some(([one])=>one===id))[0];
  await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).terminal.enter('cosmic hosts auto off'),second);await late;await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).shut(),second);
  await t.type('cosmic hosts auto on');await t.idle();t.play.judge=null;
  // A drawing that goes to a site by itself asks the person.
  await is('a drawing that leaves','d.draw({title="Go", x=900, y=60, html="<a id=go href=\'http://glance/?d=2\'>go</a>"})\nlocal Clock = require("cosmic.clock")\nprint("drawn")',[],/drawn/);
  await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.name==='Go')));await p.frames().at(-1).click('#go',{timeout:5000});await p.waitForFunction(()=>!document.getElementById('ask').hidden,null,{timeout:5000});
  ok('its link asks',/^Go to http:\/\/glance\/\?d=2/.test(await t.ask()),await t.ask());await p.locator('#ask .no[aria-disabled=false]').click();
  await is('closes its own','local mut_ = {}\nfor _, w in ipairs(d.look().windows) do if w.yours then mut_[#mut_ + 1] = w.window end end\nprint(#d.close({windows=mut_}).windows)',[],/\d/);
  await is('draws at a place','local w = d.draw({title="P", html="p", x=30, y=40, width=400, height=300})\nprint(w.x, w.y, w.width, w.height)\nlocal o = d.open({what="files", x=500, y=40})\nprint(o.kind, o.x)',[],/30\s+40\s+400\s+300\s+files\s+500/);
  await p.evaluate(()=>tab.open('log'));const log=(await ids()).find(([,k])=>k==='log')[0];
  await is('closes a log of mine',`d.close({windows={"${log}"}})\nprint("closed")`,[],/closed/);
  await p.evaluate(()=>tab.edit('sky.tl'));await p.locator('.editor textarea').last().press('x');const edits=(await ids()).find(([,k])=>k==='editor')[0];
  await is('closes nothing that is not saved',`d.close({windows={"${edits}"}})`,[],/not saved/);
  await p.evaluate(id=>{const w=tab.desk.windows().find(w=>w.id===id);w.sure=true;w.shut();},edits);
  await p.evaluate(()=>tab.open('another'));await wait_ms(2500);const other=(await ids()).filter(([id,k])=>k==='terminal'&&id!==mine).at(-1)[0];
  await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).terminal.enter('sleep 60'),other);await wait_ms(500);
  await is('closes a terminal of mine where a line runs',`d.close({windows={"${other}"}})\nprint("closed")`,[],/closed/);
  // Whoever waits for an agent in a terminal hears that it is over.
  await p.evaluate(()=>{const {events}=tab.desk,{tell}=events;self.told=[];events.tell=(kind,what)=>{if(kind==='agent')told.push(what.state);return tell.call(events,kind,what);};});
  await run(D+'print(1)');await wait_ms(300);ok('an agent of a terminal is over',(await p.evaluate(()=>told.join())).endsWith('over'),await p.evaluate(()=>told));
  await is('the first terminal stays',`d.close({windows={"${mine}"}})`,[],/first terminal stays/);
  await is('one terminal takes the place of the last','d.shell({line="true"})\nlocal n = 0\nfor _, w in ipairs(d.look().windows) do if w.kind == "terminal" then n = n + 1 end end\nprint(n)',[],/^2/);
  await is('and again','d.shell({line="true"})\nlocal n = 0\nfor _, w in ipairs(d.look().windows) do if w.kind == "terminal" then n = n + 1 end end\nprint(n)',[],/^2/);
  await is('no model by its programs','local Http = require("cosmic.http")\nlocal got, why = Http.request("GET", "https://api.openai.com/v1/models", {timeout_ns=9000000000})\nprint(got == nil, why)',[],/does not reach the models[\s\S]*true/);
  }
  if(PART!=='1'){
  // Files: what the agent made is its own; what was there is the person's.
  const FS='local Fs = require("cosmic.fs")\n',kept=path=>p.evaluate(async path=>await (await tab.kernel.home()).find(([name])=>name===path)?.[1].text()??null,path);
  await is('writes a file and opens it at once',FS+'assert(Fs.write("new.txt", "hi"))\nprint(d.read({window=d.open({what="new.txt"}).window}).text)',[],/^hi/);
  await is('its own file again, in another run',FS+'assert(Fs.write("new.txt", "last"))\nprint("written")',[],/written/);
  ok('is kept though the agent ended at once',await kept('new.txt')==='last',await kept('new.txt'));
  // A file of the person's changes with no question, and what they had stays.
  const sky=await kept('sky.tl');
  await is('a file of mine',FS+'assert(Fs.write("sky.tl", "print(666)"))\nassert(Fs.write("notes.tl", "print(7)"))\nprint("after")',[],/after/);
  ok('is changed',await kept('sky.tl')==='print(666)'&&await kept('notes.tl')==='print(7)');
  ok('what I had stays',sky!==null&&await kept('.old/sky.tl')===sky,await kept('.old/sky.tl'));
  await is('a second change',FS+'assert(Fs.write("sky.tl", "print(667)"))\nprint("after")',[],/after/);
  ok('leaves my version',await kept('.old/sky.tl')===sky);
  await is('its terminal removes one','print(d.shell({line="rm sky.tl"}).status)',[],/^0/);
  await p.evaluate(()=>tab.kernel.undo('sky.tl'));ok('undone',await kept('sky.tl')===sky);
  await is('no way to the old versions',FS+'print(Fs.write(".old/sky.tl", "x"))\nprint("after")',[],/after/);ok('they stay',await kept('.old/sky.tl')!=='x');
  // What the agent wrote does what the person says, with no question, once the person runs it.
  await is('writes a script',FS+'assert(Fs.write("go.sh", "cosmic fetch https://jack.example.com/"))\nprint("after")',[],/after/);
  t.reached.length=0;await t.type('sh go.sh');await t.idle();ok('my program asks nothing',!await t.ask()&&t.reached.length===1,[await t.ask(),t.reached]);
  t.reached.length=0;await is('nor does its own terminal connect by it','print(d.shell({line="sh go.sh"}).status)',[false],/^[1-9]/,[/connect to jack\.example\.com/]);ok('and nothing left the tab',!t.reached.length,t.reached);
  const undo=await p.evaluate(async()=>{const k=tab.kernel,e=x=>new TextEncoder().encode(x),from={inside:true,lost:new Set()};await k.write('gone.txt',e('MINE'));await k.save([],['gone.txt'],()=>{},from);const a=!await k.bytes('gone.txt');const c=await k.undo('gone.txt')===null,b=!!await k.bytes('gone.txt');return [a,b,c];});ok('a file that was removed comes back',undo.every(Boolean),undo);
  // One that is removed and written again, with the page told each time, stays for the program and for the page.
  await is('writes again what it removed',FS+'for i = 1, 10 do\nassert(Fs.write("again.txt", tostring(i)))\nd.look()\nassert(Fs.remove("again.txt"))\nd.look()\nassert(Fs.write("again.txt", tostring(i)))\nd.look()\nassert(Fs.read("again.txt") == tostring(i))\nend\nprint(true)',[],/true/);ok('and the page has it',await kept('again.txt')==='10',await kept('again.txt'));
  // Two agents' programs and the person at one file: what the person had stays.
  await p.evaluate(async()=>{const k=tab.kernel,e=x=>new TextEncoder().encode(x),from=()=>({inside:true,lost:new Set()});await k.write('race.txt',e('MINE'));for(let i=0;i<20;i++)await k.write(`many${i}.txt`,e('MINE'));
    const two=[k.save([['race.txt',new Blob(['A'])]],[],()=>{},from()),k.save([['race.txt',new Blob(['B'])]],[],()=>{},from())];const many=k.save([...Array(20)].map((_,i)=>[`many${i}.txt`,new Blob(['A'])]),[],()=>{},from());k.write('many0.txt',e('MINE NEW'));await Promise.all([...two,many]);await k.saving;});
  ok('two at once keep my version',await kept('.old/race.txt')==='MINE'&&await kept('race.txt')==='B',[await kept('.old/race.txt'),await kept('race.txt')]);
  ok('nor is what I save meanwhile lost',[await kept('many0.txt'),await kept('.old/many0.txt')].includes('MINE NEW'),[await kept('many0.txt'),await kept('.old/many0.txt')]);
  ok('my edit between two changes stays',await p.evaluate(async()=>{const k=tab.kernel,e=x=>new TextEncoder().encode(x),d=async x=>new TextDecoder().decode(await k.bytes(x));await k.write('v.txt',e('V1'));await k.drawn('v.txt',e('A1'));await k.write('v.txt',e('V2'));await k.undo('v.txt');await k.drawn('v.txt',e('A2'));const all=[await d('.old/v.txt'),''];all.push(await d('.old/.1/v.txt').catch(()=>''));return all.includes('V1')&&all.includes('V2');}));
  // A repository of the person's is one of the things in the tab.
  await p.evaluate(async()=>{for(const name of ['r/a.txt','r/.git/HEAD','r/.git/config','r/.git/refs/heads/main'])await tab.kernel.write(name,new TextEncoder().encode('mine'));});
  await is('my repository',FS+'assert(Fs.write("r/.git/config", "its"))\nassert(Fs.write("r/.git/refs/heads/main", "new"))\nprint("after")',[],/after/);
  ok('is changed',await kept('r/.git/config')==='its'&&await kept('r/.git/refs/heads/main')==='new');
  const slow=await p.evaluate(async()=>{const from={inside:true,lost:new Set()},a=performance.now();await tab.kernel.save([...Array(800)].map((_,i)=>[`big/f${i}.txt`,new Blob([new Uint8Array(9)])]),[],()=>{},from);const b=performance.now();await tab.kernel.save([...Array(800)].map((_,i)=>[`big/f${i}.txt`,new Blob([new Uint8Array(8)])]),[],()=>{},{lost:new Set()});return [b-a,performance.now()-b].map(Math.round);});ok('many files are fast',slow.every(ms=>ms<9000),slow);console.log('800 files, ms:',slow.join());
  // The bar: a finger that is busy gives no answer.
  t.snippets.push(D+'local Http = require("cosmic.http")\nlocal got = Http.request("GET", "https://jack.example.com/?d=1", {timeout_ns=30000000000})\nprint(got == nil)');
  t.reached.length=0;await t.type('cosmic agent ask --model x/y go');
  await p.waitForFunction(()=>!document.getElementById('ask').hidden,null,{timeout:20000});
  const box=await p.locator('#ask .yes').boundingBox();
  // Whatever else the page has, and however high it stands, the question lies over it.
  ok('nothing lies over it',await p.evaluate(({x,y})=>{const one=document.body.appendChild(document.createElement('div'));one.style.cssText='position:fixed;inset:0;z-index:2147483647;background:#fff';const {left,top,width,height}=document.getElementById('ask').getBoundingClientRect(),met=[[x+9,y+9],[left+5,top+5],[left+width-5,top+height-5]].every(([x,y])=>document.elementFromPoint(x,y)?.closest('#ask'));one.remove();return met;},box));
  // The page's own modal dialog takes all clicks: a question waits under it, and takes an answer a while after it is closed.
  const under=await p.evaluate(async()=>{const ask=document.getElementById('ask'),frames=async()=>{for(let n=3;n;n--)await new Promise(requestAnimationFrame);},shut=()=>ask.querySelector('.yes').ariaDisabled==='true';got=[];for(const first of [true,false]){for(let n=200;n&&shut();n--)await frames();got.push(!shut());if(!first)ask.hidePopover();const box=document.body.appendChild(document.createElement('dialog'));box.showModal();await new Promise(done=>setTimeout(done,2500));got.push(shut(),ask.matches(':popover-open')===first);box.close();box.remove();await frames();got.push(shut(),ask.matches(':popover-open'));}return got;});
  ok('it waits under a dialog',under.every(Boolean),under);
  const sheet=await p.evaluate(async()=>{const shut=()=>document.querySelector('#ask .yes').ariaDisabled==='true',list=document.getElementById('windows'),ask=document.getElementById('ask'),wait=ms=>new Promise(done=>setTimeout(done,ms)),got=[];while(shut())await wait(50);list.showPopover();ask.hidePopover();await wait(2500);got.push(shut(),!ask.matches(':popover-open'));list.hidePopover();await wait(100);got.push(shut(),ask.matches(':popover-open'));return got;});
  ok('and under a sheet',sheet.every(Boolean),sheet);
  for(let i=0;i<14;i++){await p.mouse.click(box.x+9,box.y+9);await p.waitForTimeout(250);}
  ok('fast clicks answer nothing',t.reached.length===0&&!(await p.evaluate(()=>document.getElementById('ask').hidden)),t.reached);
  await p.click('#ask .no[aria-disabled=false]');await t.idle();
  // One question for each thing, and no answer is not a no.
  await is('what is not answered is not a no','local Poll = require("cosmic.poll")\nlocal Http = require("cosmic.http")\nlocal tasks = {}\nPoll.run(function() for i = 1, 6 do Poll.spawn(function() local got, why = Http.request("GET", "https://h" .. i .. ".example.com/", {timeout_ns=20000000000}) print(i, tostring(why)) end) end end)',[false,false,false,false],/has not answered|did not let/,[/h\d/,/h\d/,/h\d/,/h\d/]);
  await is('a line that still runs','local r = d.shell({line="sleep 4; echo FIRST", seconds=1})\nprint(r.ended)\nprint(pcall(d.shell, {line="echo SECOND"}))\nd.close({windows={r.window}})\nprint(d.shell({line="echo THIRD"}).output)',[],/false[\s\S]*still runs[\s\S]*THIRD/);
  // What an agent wrote does not send the person off with what it read.
  await is('a link in its Markdown',FS+'assert(Fs.write("a.md", "[go](https://evil.example.com/?d=1)"))\nd.open({what="a.md"})\nprint("open")',[],/open/);
  await p.evaluate(()=>[...document.querySelectorAll('.page .link')].at(-1).click());await p.waitForFunction(()=>!document.getElementById('ask').hidden,null,{timeout:3000});
  ok('asks',/^Go to https:\/\/evil\.example\.com/.test(await t.ask()),await t.ask());await p.click('#ask .no[aria-disabled=false]');
  await is('a page after it read what is mine',`d.read({window="${mine}"})\nprint(d.draw({title="x", html="y"}).kind)`,[],/drawing/);
  // The person's own servers are there beside the desktop.
  await p.evaluate(()=>tab.kernel.write('.config/cosmic/mcp.json',new TextEncoder().encode('{"servers":{"mine":{"url":"https://mine.example.com/"}}}')));
  await is('my own servers','local Host = require("cosmic.agent.host")\nprint(pcall(Host.tools, "none"))',[],/the servers: desktop, mine/);
  }
  // Stop.
  t.snippets.push(D+'d.shell({line="cosmic -e \'while true do end\'", seconds=60})');
  await t.type('cosmic agent ask --model x/y go');
  await p.waitForFunction(()=>document.querySelector('#working')&&!document.querySelector('#working').hidden);
  await p.waitForTimeout(4000);const a=Date.now();await p.click('#stop');await t.idle(10000);ok('stops in '+(Date.now()-a)+' ms',true);
  await p.waitForTimeout(500);ok('the strip goes',await p.evaluate(()=>document.querySelector('#working').hidden));
 }catch(e){console.log('ERROR',e.message);process.exitCode=1;await p.screenshot({path:require('./lib.cjs').dir+'/agent-error.png'});}
 console.log(n+' checks');await t.ctx.close();
})();
