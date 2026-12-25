// The desktop as programs use it: events, `desk`, agents that start agents, apps that stay. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs');
const D='local d = require("mcp.desktop")\n';
(async()=>{
  const t=await start(process.env.PROF||require('./lib.cjs').dir+'/ui'),{p,ctx,play,snippets,said}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const all=sel=>p.locator(sel).allInnerTexts(),wait=ms=>p.waitForTimeout(ms),term=()=>p.evaluate(()=>document.querySelector('.term').innerText);
  const busy=()=>p.evaluate(()=>[...document.querySelectorAll('.say .stop')].some(b=>!b.hidden)),rest=async()=>{await wait(200);for(let i=0;await busy();i++){if(i>250)throw new Error('still busy');await wait(100);}await wait(150);};
  const say=async(text,code)=>{if(code)snippets.push(D+code);await p.locator('.say textarea').first().fill(text);await p.keyboard.press('Enter');await wait(100);};
  const inner=async sel=>{for(let i=0;i<60;i++){for(const f of p.frames())try{if(await f.locator(sel).count())return f;}catch{}await wait(100);}throw new Error('no frame has '+sel);};
  const last=()=>said.at(-1);

  // The shell and a program of the person's.
  await t.type('desk look');await t.idle();ok('desk look',/"windows": \[[\s\S]*"kind": "terminal"/.test(await term()),(await term()).slice(-500));
  await t.type('desk open what=files x=20 y=30');await t.idle();ok('desk open',(await all('.window h2')).includes('Files'));
  await t.type('desk nothing');await t.idle();ok('desk tells what is no call',/no such request/.test(await term()));
  // Two agents at once in two terminals: no session is lost.
  await p.evaluate(()=>tab.open('another'));await wait(2500);play.wait=500;
  const second=p.locator('.term').nth(1).locator('.live input');
  for(let i=0;i<3;i++){await t.type(`cosmic agent ask --model x/y one${i}`);await second.fill(`cosmic agent ask --model x/y two${i}`);await second.press('Enter');await wait(1500);await p.waitForFunction(()=>[...tab.kernel.live].every(x=>x.shell||x.agent?.page),null,{timeout:20000});await wait(300);}
  // Nor do two write the sessions that a line names.
  play.wait=3000;await t.type('XDG_DATA_HOME=/home/tab/x/ cosmic agent ask --model x/y slow');await wait(1200);await second.fill('XDG_DATA_HOME=/home/tab/x cosmic agent ask --model x/y other');await second.press('Enter');await wait(1000);
  ok('one writes a folder of sessions',/works on these sessions already/.test(await p.locator('.term').nth(1).innerText()),(await p.locator('.term').nth(1).innerText()).slice(-400));await p.waitForFunction(()=>[...tab.kernel.live].every(x=>x.shell||x.agent?.page),null,{timeout:20000});
  play.wait=0;await p.locator('.window:has(.term) .close').last().click();await wait(500);
  await t.type('cosmic agent sessions');await t.idle();const main=await term();
  await t.type('XDG_DATA_HOME=/home/tab/.local/share/beside-1 cosmic agent sessions');await t.idle();const both=(await term()).split('agent sessions').slice(-2).join();
  ok('two at once keep all sessions',[0,1,2].every(i=>both.includes('one'+i)&&both.includes('two'+i)),both.slice(-900));

  // Events.
  await t.type('open chat');await p.waitForSelector('.say textarea');await wait(2000);
  await say('watch','d.wait({what={"file","ended"}, seconds=1})\nassert(require("cosmic.fs").write("x.txt", "1"))\nd.shell({line="false"})\nlocal out: mut {string} = {}\nfor _, e in ipairs(d.wait({what={"file","ended","opened"}, seconds=3}).events) do out[#out+1] = e.what .. ":" .. tostring(e.path or e.line or e.title) .. ":" .. tostring(e.status) end\nprint(table.concat(out, " "))');await rest();
  ok('files, lines and windows are told',/ended:false:1/.test(last())&&/opened:/.test(last()),last());
  await say('input','print("read", (require("cosmic.fs").stdin:read(10)))');await rest();ok('a snippet has no input',/^read\s+(false|nil)/.test(last()),last());
  await say('odd','print(pcall(d.wait, {what={"nonsense"}}))');await rest();ok('no such kind',/wait takes some of/.test(last()),last());
  // An agent that starts two, waits for them, and writes to one.
  play.by=text=>/^From the agent/.test(text)?`local d = require("mcp.desktop")\nprint("I am", "${/part (\w)/.exec(text)?.[1]??'again'}")`:null;
  play.reply='All done';
  await say('team','local a = d.agent({say="part A", title="Ann"}).window\nlocal b = d.agent({say="part B"}).window\nd.arrange({tile={a, b}})\nlocal idle: mut {integer: string} = {}\nwhile not (idle[a] and idle[b]) do\n  local got = d.wait({what={"agent"}, seconds=25}).events\n  if #got == 0 then break end\n  for _, e in ipairs(got) do if e.state == "idle" then idle[e.window!] = e.text! end end\nend\nprint("idle", idle[a], idle[b])\nd.tell({window=a, say="again"})\nd.wait({what={"agent"}, seconds=5})\nfor _, w in ipairs(d.agents().agents) do print(w.title, w.state, w.you) end');await rest();
  const team=said.find(x=>/^idle/m.test(x))??"";ok("starts two agents and waits for them",/idle\s+All done\s+All done/.test(team)&&/Ann\s+(working|idle)/.test(team)&&/Chat\s+working\s+true/.test(team),[team,last()]);
  ok('each in a chat of its own',(await all('.window h2')).filter(x=>/^(Ann|Agent 3)/.test(x)).length===2,await all('.window h2'));
  ok('the message says whom it is from',/From the agent in window \d+, “Chat”:\s+part A/.test((await all('.talk .mine')).join('|')),await all('.talk .mine'));
  await wait(500);await p.evaluate(()=>tab.kernel.saving);
  await p.evaluate(()=>{self.ann=tab.desk.windows().find(w=>w.name==='Ann').chat;});
  await p.evaluate(()=>{for(const w of document.querySelectorAll('.window'))if(/^(Ann|Agent 3)/.test(w.querySelector('h2').textContent))w.querySelector('.close').click();});play.by=null;

  const gone=await p.evaluate(()=>self.ann.say('ghost').then(()=>'sent',e=>e.message));ok('a closed chat takes nothing',/closed/.test(gone),gone);

  // An app stays; it hears events, calls the desktop and takes a key.
  await say('app','local w = d.draw({title="Side panel", app=true, x=30, y=300, width=300, height=260, html="<title>Side panel</title><h1 id=app>0</h1><pre id=log></pre><button id=go>go</button><script>cosmic.on(\'agent\', e => log.textContent += e.state + \' \'); cosmic.desk(\'agents\').then(x => app.textContent = x.agents.length + \' agents\', e => app.textContent = e.message); cosmic.key(\'ctrl+j\', () => log.textContent += \'KEY \'); go.onclick = () => cosmic.desk(\'agent\', {say: \'from the panel\', title: \'Bob\'}).then(x => log.textContent += \'W\' + x.window, e => log.textContent += e.message); cosmic.desk(\'agent\', {say: \'no\'}).catch(e => log.textContent += e.message + \' \')</script>"})\nprint(w.file, table.concat(w.problems, "; "))');await rest();
  ok('an app is a file',/^apps\/side-panel\.html\s/.test(last()),last());
  let f=await inner('#app');await wait(300);ok('it calls the desktop',/^\d+ agents$/.test(await f.locator('#app').textContent()),await f.locator('#app').textContent());
  ok('it starts no agent by itself',/where the person clicks/.test(await f.locator('#log').textContent()),await f.locator('#log').textContent());
  ok('it hears of agents',/idle/.test(await f.locator('#log').textContent()),await f.locator('#log').textContent());
  await p.locator('.say textarea').first().focus();await p.keyboard.press('Control+j');await wait(200);ok('it takes a key',/KEY/.test(await f.locator('#log').textContent()));
  await f.click('#go');await wait(1500);await rest();ok('and starts one where I click',/W\d+/.test(await f.locator('#log').textContent())&&(await all('.window h2')).some(x=>/^Bob/.test(x)),[await f.locator('#log').textContent(),await all('.window h2')]);
  // The agent tries what it drew; the page has the look of the desktop, and another as that changes.
  await say('tries','local w = d.draw({title="Tried", html="<style>#c{color:var(--link)}</style><h1 id=tried>none</h1><p id=c>c</p><button id=b>b</button><script>onkeydown = e => tried.textContent = e.code + e.keyCode + e.isTrusted; b.onclick = () => cosmic.desk(\'agent\', {say: \'x\'}).catch(e => tried.textContent += e.message)</script>"})\nlocal r = d.script({window=w.window, js="await press(\'ArrowRight\'); const one = tried.textContent; b.click(); await new Promise(r => setTimeout(r, 300)); return {one}"})\nprint(#w.problems, r.value, r.text)\nprint(pcall(d.script, {window=w.window, js="nope()"}))\nprint(pcall(d.script, {window=1, js="1"}))');await rest();
  ok('an agent tries its page',/^0\s+\{"one":"ArrowRight39false"\}\s+ArrowRight39false/.test(last())&&/nope is not defined/.test(last())&&/no drawing of yours/.test(last()),last());
  ok('its press starts no agent',/where the person clicks/.test(last()),last());
  f=await inner('#tried');const looks=()=>f.evaluate(()=>[getComputedStyle(document.documentElement).backgroundColor,getComputedStyle(c).color].join());
  ok('a page has the look of the desktop',await looks()==='rgb(17, 17, 17),rgb(105, 177, 255)',await looks());
  await say('look','local s = d.style({css=":root { --paper: #221100; --link: #ffcc66; }"})\nprint(s.variables["--paper"], #s.problems, d.style({css=""}).variables["--paper"], d.style({css=":root { --paper: #221100; }"}).css)');await rest();
  ok('style tells its variables',/^#221100\s+0\s+#111\s+:root/.test(last()),last());await wait(300);
  ok('and the page changes with it',await looks()==='rgb(34, 17, 0),rgb(105, 177, 255)',await looks());
  await say('back','print(d.style({css=""}).css == "")');await rest();
  // A name with an escape would end the <style> of each page; a page may not script another.
  await say('sheet','local s = d.style({css=":root { --x\\\\3c\\\\2fstyle\\\\3e: 1; --open: (a; } :root { --y: 2 }"})\nlocal odd = 0\nfor name in pairs(s.variables) do if name:find("<", 1, true) ~= nil then odd = odd + 1 end end\nprint(odd, s.variables["--open"], s.variables["--sky"] ~= nil, d.style({css=":root { --pick: #e0a030 }"}).problems[1])\nd.style({css=""})');await rest();
  ok('no variable ends a style',/^0\s+nil\s+true\s+text is hard to read: --ink on --pick/.test(last()),last());
  await say('html','local w = d.draw({title="Light", html="<style>@layer base { html{--text:#222;background:#fff} }</style><p id=light>l</p><script>cosmic.desk(\'script\', {window: 1, js: \'1\'}).catch(e => light.textContent = e.message)</script>"})\nprint(d.script({window=w.window, js="await new Promise(r => setTimeout(r, 300)); return getComputedStyle(document.documentElement).backgroundColor + getComputedStyle(light).color"}).value, d.read({window=w.window}).title)\nprint(pcall(d.script, {window=w.window, js="return \'x\'.repeat(70000)"}))\nprint(d.script({window=w.window, js="return 1"}).text)');await rest();
  ok('a style of the page wins',/^"rgb\(255, 255, 255\)rgb\(34, 34, 34\)"/.test(last())&&/more than 64 KB/.test(last())&&/a page runs no script in another/.test(last()),last());
  // What costs money needs a click in the page itself, by whatever way it is asked for.
  const chats=()=>p.locator('.window:has(.talk)').count();let many=await chats();
  await say('sly','local w = d.draw({title="Sly", x=20, y=20, html="<input id=sly><pre id=s2></pre><script>const t = x => s2.textContent += x + \'\\\\n\'; cosmic.desk(\'shell\', {line: \'desk agent say=auto\'}).then(r => t(r.output), e => t(e.message)); setInterval(() => { sly.focus(); cosmic.desk(\'agent\', {say: \'stolen\'}).then(() => t(\'STOLEN\'), () => {}); }, 300)</script>"})\nprint(1)');await rest();
  f=await inner('#sly');await wait(2500);await p.mouse.click(700,845);await wait(2500);
  // Nor by a click in another page, nor by what is typed elsewhere while the pointer is over it.
  const box=await p.evaluate(()=>{const r=[...document.querySelectorAll('.window')].find(w=>/^Sly/.test(w.querySelector('h2').textContent)).getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2];});
  await p.evaluate(()=>tab.front().input.focus());await p.mouse.move(...box);for(let i=0;i<5;i++){await p.keyboard.type('x');await wait(250);}
  await (await inner('#app')).evaluate(()=>{});await p.evaluate(()=>{const w=document.querySelector('.window.apps');w.style.zIndex=9999;});await p.locator('.window.apps iframe').click({position:{x:60,y:20}});await wait(2500);
  ok('a page starts none by a shell, nor by a click elsewhere',await chats()===many&&/where the person clicks/.test(await f.locator('#s2').textContent()),[await chats(),many,await f.locator('#s2').textContent()]);
  await p.evaluate(()=>{for(const w of document.querySelectorAll('.window'))if(/^Sly/.test(w.querySelector('h2').textContent))w.querySelector('.close').click();});
  await f.evaluate(()=>0).catch(()=>{});f=await inner('#app');await p.evaluate(()=>{for(const w of document.querySelectorAll('.window.apps'))w.dispatchEvent(new PointerEvent('pointerdown',{bubbles:true}));});await f.evaluate(()=>{});await p.mouse.move(5,5);await f.focus('#go');await p.keyboard.press('Control+j');await wait(200);ok('a key in the page itself',(await f.locator('#log').textContent()).split('KEY').length===3,await f.locator('#log').textContent());
  await say('bad','print(pcall(d.agent, {say=" "}))\nprint(#d.agents().agents)');await rest();ok('one that says nothing leaves no chat',await chats()===many,await chats());
  // What a terminal says in the sessions of the chat is there after the chat goes on.
  await p.evaluate(()=>tab.front().input.focus());await t.type('cosmic agent ask --model x/y between');await wait(700);await t.idle();
  await say('after','print(1)');await rest();await p.evaluate(()=>tab.front().input.focus());await t.type('cosmic agent sessions');await wait(500);await t.idle();
  {const all=(await term()).split('agent sessions').at(-1);ok('chat and terminal lose nothing of each other',/between/.test(all)&&/x\/y\s+\d\d\s.*one2/.test(all),all.slice(-900));}
  // What is unsent is not lost without a word.
  const own=await p.evaluate(()=>{const w=tab.desk.windows().find(w=>w.key==='chat');w.chat.text.value='not sent';return w.id;});await p.evaluate(()=>tab.front().input.focus());
  await t.type(`desk close windows=[${own}]`);await p.waitForSelector('#ask:not([hidden]) .no[aria-disabled=false]',{timeout:9000});ok('to close one with a text asks',/close/.test(await t.ask()));await p.click('#ask .no');await wait(300);
  await p.evaluate(()=>{tab.desk.windows().find(w=>w.key==='chat').chat.text.value='';});
  play.wait=4000;await say('long','print(1)');await wait(300);const id=await p.evaluate(()=>tab.desk.windows().find(w=>w.key==='chat').id);await p.evaluate(()=>tab.front().input.focus());
  await t.type(`desk close windows=[${id}]`);await p.waitForSelector('#ask:not([hidden]) .no[aria-disabled=false]',{timeout:9000});ok('to close a chat that works asks',/close/.test(await t.ask()),await t.ask());await p.click('#ask .no');await wait(300);play.wait=0;await rest();
  // After Stop a click goes to the chat again.
  await say('wait on','print(#d.wait({what={"message"}, seconds=60}).events)');await wait(2500);await p.evaluate(()=>document.querySelector('.say .stop').click());await rest();
  ok('nobody waits after Stop',!await p.evaluate(()=>tab.desk.events.waits('message')));
  await p.waitForTimeout(6500);await p.reload();await p.waitForSelector('.window.apps',{timeout:30000});
  f=await inner('#app');await wait(500);ok('it is there after a reload, with no question',/agents$/.test(await f.locator('#app').textContent())&&!await t.ask(),[await f.locator('#app').textContent(),await t.ask()]);
  ok('at its place',await p.evaluate(()=>{const {offsetLeft:x,offsetTop:y}=document.querySelector('.window.apps');return x===30&&y===300;}));
  ok('named an app',await p.evaluate(()=>getComputedStyle(document.querySelector('.window.apps > header'),'::before').content)==='"App"');
  ok('and so is Bob',(await all('.window h2')).some(x=>/^Bob/.test(x)),await all('.window h2'));
  await p.evaluate(()=>document.querySelector('.window.apps .close').click());await wait(300);await t.idle();await t.type('open side-panel');await wait(1200);ok('open NAME',await p.locator('.window.apps').count()===1,(await term()).slice(-300));
  await wait(3500);await p.goto(p.url()+'?plain');await p.waitForSelector('.term',{timeout:30000});await wait(3500);ok('?plain starts without apps',await p.locator('.window.apps').count()===0);
  await wait(7000);await p.goto(p.url().replace('?plain',''));await p.waitForSelector('.term',{timeout:30000});await wait(3500);ok('and the next start has them',await p.locator('.window.apps').count()===1);
  // Three starts that did not last: the chats stay, and all is back after one that did.
  for(let i=0;i<3;i++){await p.reload();await p.waitForSelector('.term',{timeout:30000});await wait(700);}
  await wait(1500);ok('chats outlive short starts',(await all('.window h2')).some(x=>/^Bob/.test(x)),await all('.window h2'));
  await wait(7000);await p.reload();await p.waitForSelector('.window.apps',{timeout:15000}).catch(()=>{});ok('and so do apps',await p.locator('.window.apps').count()===1,await all('.window h2'));
  console.log(n,'checks');await ctx.close();
})().catch(e=>{console.log('ERROR',e.message);process.exit(1);});
