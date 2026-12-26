// The desktop as programs use it: events, `desk`, agents that start agents, apps that stay. Needs `node desktop/serve.mjs`.
const {start,WINDOWS}=require('./agent.cjs');
const D='local d = require("mcp.desktop")\n'+WINDOWS;
(async()=>{
  const t=await start(process.env.PROF||require('./lib.cjs').dir+'/ui'),{p,ctx,play,snippets,said}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const all=sel=>p.locator(sel).allInnerTexts(),wait=ms=>p.waitForTimeout(ms),term=()=>p.evaluate(()=>document.querySelector('.term').innerText);
  const busy=()=>p.evaluate(()=>[...document.querySelectorAll('.window:has(.say) > header > .stop')].some(b=>!b.hidden)),rest=async()=>{await wait(200);for(let i=0;await busy();i++){if(i>250)throw new Error('still busy');await wait(100);}await wait(150);};
  const say=async(text,code)=>{if(code)snippets.push(D+code);await p.locator('.say textarea').first().fill(text);await p.keyboard.press('Enter');await wait(100);};
  const inner=async sel=>{for(let i=0;i<60;i++){for(const f of p.frames())try{if(await f.locator(sel).count())return f;}catch{}await wait(100);}throw new Error('no frame has '+sel);};
  const last=()=>said.at(-1);

  // The shell and a program of the person's.
  await t.type('desk app name=files');await t.idle();ok('desk makes the calls of an agent',/"built_in": true/.test(await term()),(await term()).slice(-500));
  await t.type('desk open what=files x=20 y=30');await t.idle();ok('desk open',(await all('.window h2')).includes('Files'));
  await t.type('desk look');await t.idle();ok('desk tells what is no call',/no such call: want one of open/.test(await term()));
  // Two agents at once in two terminals: no session is lost.
  await p.evaluate(()=>tab.open('another'));await wait(2500);play.wait=500;
  const second=p.locator('.term').nth(1).locator('.live .entry');
  for(let i=0;i<3;i++){await t.type(`cosmic agent ask --model x/y one${i}`);await second.fill(`cosmic agent ask --model x/y two${i}`);await second.press('Enter');await wait(1500);await p.waitForFunction(()=>[...tab.kernel.live].every(x=>x.shell||x.agent?.page),null,{timeout:20000});await wait(300);}
  // Nor do two write the sessions that a line names.
  play.wait=3000;await t.type('XDG_DATA_HOME=/home/tab/x/ cosmic agent ask --model x/y slow');await wait(1200);await second.fill('XDG_DATA_HOME=/home/tab/x cosmic agent ask --model x/y other');await second.press('Enter');await wait(1000);
  ok('one writes a folder of sessions',/another agent works on these sessions/.test(await p.locator('.term').nth(1).innerText()),(await p.locator('.term').nth(1).innerText()).slice(-400));await p.waitForFunction(()=>[...tab.kernel.live].every(x=>x.shell||x.agent?.page),null,{timeout:20000});
  play.wait=0;await p.locator('.window:has(.term) .close').last().click();await wait(500);
  await t.type('cosmic agent sessions');await t.idle();const main=await term();
  await t.type('XDG_DATA_HOME=/home/tab/.local/share/beside-1 cosmic agent sessions');await t.idle();const both=(await term()).split('agent sessions').slice(-2).join();
  ok('two at once keep all sessions',[0,1,2].every(i=>both.includes('one'+i)&&both.includes('two'+i)),both.slice(-900));

  // Events.
  await t.type('open chat');await p.waitForSelector('.say textarea');await wait(2000);
  await say('watch','local events <close> = Fs.open_read("/dev/events")!\nassert(Fs.write("x.txt", "1"))\nd.shell({line="false"})\nlocal said = ""\nwhile not said:find("\\"ended\\"", 1, true) do said = said .. tostring(events:read(1000000)!) end\nprint(said)');await rest();
  ok('files, lines and windows are told',/"ended"[^\n]*"line":"false"[^\n]*"status":1/.test(last())&&/"opened"/.test(last())&&/"path":"x.txt"/.test(last()),last());
  await say('input','print("read", (require("cosmic.fs").stdin:read(10)))');await rest();ok('a snippet has no input',/^read\s+(false|nil)/.test(last()),last());
  // An agent that starts two, waits for them, and writes to one.
  play.by=text=>/^From the agent/.test(text)?`local d = require("mcp.desktop")\nprint("I am", "${/part (\w)/.exec(text)?.[1]??'again'}")`:null;
  play.reply='All done';
  await say('team','local a = d.agent({say="part A", title="Ann"}).window\nlocal b = d.agent({say="part B"}).window\nctl(a, "place 0 0 50% 100%\\nplace 0 0 40% 100%")\nctl(b, "place 50% 0 40% 100%")\nlocal events <close> = Fs.open_read("/dev/events")!\nlocal idle: mut {string: string} = {}\nwhile not (idle[a] and idle[b]) do\n  for line in tostring(events:read(1000000)!):gmatch("[^\\n]+") do local e = Json.decode_object(line)! if e["state"] == "idle" then idle[tostring(e["window"])] = tostring(e["text"]) end end\nend\nprint("idle", idle[a], idle[b])\nd.tell({window=a, say="again"})\nlocal _ = events:read(1000000)!\nfor _, w in ipairs(d.agents().agents) do print(w.title, w.state, w.you) end');await rest();
  const team=said.find(x=>/^idle/m.test(x))??"";ok("starts two agents and waits for them",/idle\s+All done\s+All done/.test(team)&&/Ann\s+(working|idle)/.test(team)&&/Chat\s+working\s+true/.test(team),[team,last()]);
  ok('each in a chat of its own',(await all('.window h2')).filter(x=>/^(Ann|Agent 3)/.test(x)).length===2,await all('.window h2'));
  ok('the message says whom it is from',/From the agent in window \w+, “Chat”:\s+part A/.test((await all('.told .page > blockquote:has(> :not(blockquote))')).join('|')),await all('.told .page > blockquote:has(> :not(blockquote))'));
  await wait(500);await p.evaluate(()=>tab.kernel.saving);
  await p.evaluate(()=>{self.ann=tab.desk.windows().find(w=>w.name==='Ann').chat;});
  await p.evaluate(()=>{for(const w of document.querySelectorAll('.window'))if(/^(Ann|Agent 3)/.test(w.querySelector('h2').textContent))w.querySelector('.close').click();});play.by=null;

  const gone=await p.evaluate(()=>self.ann.say('ghost').then(()=>'sent',e=>e.message));ok('a closed chat takes nothing',/closed/.test(gone),gone);

  // An app stays; it calls the desktop and takes a key.
  const PANEL=`local Fs = require("cosmic.fs")
Fs.mkdirs("apps")!
Fs.write("apps/side-panel.tl", [=[
local Json = require("cosmic.json")
local Ui = require("cosmic.ui")
local log = ""
local function start(who: string)
  local got, why = Ui.desk("agent", { say = "from the panel", title = who })
  log = log .. (if got ~= nil then "started" else why.message end) .. " "
end
start("Nobody")
local sly, _ = Ui.desk("shell", { line = "desk agent say=auto title=Sly" })
log = log .. Json.encode_any(sly)! .. " "
Ui.run({
  title = "Side panel",
  key = function(key: string) log = log .. "KEY" .. key .. " " end,
  draw = function(): Ui.Node
    local got, why = Ui.desk("agents")
    return Ui.column({ Ui.text(if got ~= nil then "has agents" else why.message end, "title"), Ui.text(log), Ui.button("go", function() start("Bob") end) })
  end,
})
]=])!
local w = d.open({what="side-panel", x=30, y=300, width=300, height=260})
print(w.file, table.concat(w.problems, "; "))`;
  await say('app',PANEL);await rest();
  ok('an agent writes an app and opens it',/^apps\/side-panel\.tl\s*$/.test(last()),last());
  const side=p.locator('.window.apps',{has:p.locator('h2',{hasText:'Side panel'})}),panel=async want=>{for(let i=0;i<60;i++){const x=await side.locator('.app').innerText().catch(()=>'');if(want.test(x))return true;await wait(100);}return false;};
  ok('it calls the desktop',await panel(/has agents/),await all('.window.apps'));
  ok('it starts no agent by itself',await panel(/presses[\s\S]*presses/)&&!(await all('.window h2')).some(x=>/^(Nobody|Sly)/.test(x)),await all('.window.apps'));
  await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.name==='Side panel')));
  await side.locator('h2').click();await p.keyboard.press('j');ok('it takes a key',await panel(/KEYj/),await all('.window.apps'));
  await side.locator('button',{hasText:/^go$/}).click();await wait(1500);await rest();ok('and starts one where I click',await panel(/started/)&&(await all('.window h2')).some(x=>/^Bob/.test(x)),[await all('.window.apps'),await all('.window h2')]);
  // The app that the calls give as an example is one that works.
  const told=await p.evaluate(()=>tab.cosmic('calls').then(got=>got.text)),part=(from,to)=>told.slice(told.indexOf(from),told.indexOf(to,told.indexOf(from))+to.length),example=part('Fs.mkdirs("apps")!','.problems, "\\n"))');
  await say('books','local Fs = require("cosmic.fs")\n'+example);await rest();const books=p.locator('.window.apps',{has:p.locator('h2',{hasText:'Books'})});
  await books.locator('input').fill('Emma');await books.locator('input').press('Enter');await books.locator('.app').getByText('Emma').waitFor({timeout:8000}).catch(()=>{});
  ok('the example of an app works',/^\s*$/.test(last())&&/Emma/.test(await books.locator('.app').innerText()),[last(),example.slice(0,300)]);await books.locator('.close').click();
  // And so does that of a surface, which moves once it is pressed.
  await say('ball',part('Host.write("apps/ball.tl"','\n]=])')+'\nprint(table.concat(d.open({ what = "ball" }).problems, "\\n"))');await rest();const ball=p.locator('.window.apps',{has:p.locator('h2',{hasText:'Ball'})}),field=ball.locator('canvas:not(.unseen)').last();
  const looked=async()=>(await field.screenshot()).toString('base64'),stands=[await looked()];await wait(400);stands.push(await looked());await field.click();await wait(300);stands.push(await looked());await wait(300);stands.push(await looked());
  ok('and that of one with a surface',/^\s*$/.test(last())&&stands[0]===stands[1]&&new Set(stands).size===3,[last(),stands.map(x=>x.length)]);await ball.locator('.close').click();
  await say('deep','Host.write("apps/deep.tl", [=[\nlocal Ui = require("cosmic.ui")\nUi.run({ title = "Deep", draw = function(): Ui.Node return Ui.surface("the sea", 1500, function(pen: Ui.Pen) pen:clear("blue") end) end })\n]=])\nprint(table.concat(d.open({ what = "deep" }).problems, "|"))');await rest();
  ok('a surface that ends out of sight is told',/^the surface "the sea" is 1500 high, and its last \d+ pixels are out of sight/.test(last()),last());await p.locator('.window.apps',{has:p.locator('h2',{hasText:'Deep'})}).locator('.close').click();
  // A page of the agent's stands still, and it is told so. It has the look of the desktop, and another as that changes.
  await say('tries','local w = d.draw({title="Tried", html="<style>#c{color:var(--link)}</style><h1 id=tried>none</h1><p id=c>c</p><button onclick=\\"tried.textContent=1\\">b</button><script>tried.textContent = 2</script>"})\nprint(#w.problems, w.problems[1])');await rest();
  ok('an agent is told that its scripts do not run',/^1\s+its scripts do not run.*as an app, apps\/NAME\.tl/.test(last())&&await (await inner('#tried')).locator('#tried').textContent()==='none',last());
  let f=await inner('#tried');const looks=()=>f.evaluate(()=>[getComputedStyle(document.documentElement).backgroundColor,getComputedStyle(c).color].join());
  ok('a page has the look of the desktop',await looks()==='rgb(17, 17, 17),rgb(105, 177, 255)',await looks());
  await say('look','local s = d.style({css=":root { --paper: #221100; --link: #ffcc66; }"})\nprint(s.variables["--paper"], #s.problems, d.style({css=""}).variables["--paper"], d.style({css=":root { --paper: #221100; }"}).css)');await rest();
  ok('style tells its variables',/^#221100\s+0\s+#111\s+:root/.test(last()),last());await wait(300);
  ok('and the page changes with it',await looks()==='rgb(34, 17, 0),rgb(105, 177, 255)',await looks());
  await say('back','print(d.style({css=""}).css == "")');await rest();
  // A name with an escape would end the <style> of each page.
  await say('sheet','local s = d.style({css=":root { --x\\\\3c\\\\2fstyle\\\\3e: 1; --open: (a; } :root { --y: 2 }"})\nlocal odd = 0\nfor name in pairs(s.variables) do if name:find("<", 1, true) ~= nil then odd = odd + 1 end end\nprint(odd, s.variables["--open"], s.variables["--sky"] ~= nil, d.style({css=":root { --pick: #e0a030 }"}).problems[1])\nd.style({css=""})');await rest();
  ok('no variable ends a style',/^0\s+nil\s+true\s+text is hard to read: --ink on --pick/.test(last()),last());
  await say('html','local w = d.draw({title="Light", html="<style>@layer base { html{--text:#222;background:#fff} }</style><p id=light>l</p>"})\nprint(body(w.window))');await rest();f=await inner('#light');
  const light=await f.evaluate(()=>getComputedStyle(document.documentElement).backgroundColor+getComputedStyle(document.querySelector('#light')).color);ok('a style of the page wins',light==='rgb(255, 255, 255)rgb(34, 34, 34)',light);
  const chats=()=>p.locator('.window:has(.told)').count(),many=await chats();
  await say('bad','print(pcall(d.agent, {say=" "}))\nprint(#d.agents().agents)');await rest();ok('one that says nothing leaves no chat',await chats()===many,await chats());
  // What a terminal says in the sessions of the chat is there after the chat goes on.
  const home=`XDG_DATA_HOME=~/.local/share/windows/${await p.evaluate(()=>tab.desk.windows().find(w=>w.key==='chat').id)} `;
  await p.evaluate(()=>tab.front().input.focus());await t.type(home+'cosmic agent ask --model x/y between');await wait(700);await t.idle();
  await say('after','print(1)');await rest();await p.evaluate(()=>tab.front().input.focus());await t.type(home+'cosmic agent sessions');await wait(500);await t.idle();
  {const all=(await term()).split('agent sessions').at(-1);ok('chat and terminal lose nothing of each other',/between/.test(all)&&/claude-sonnet[^\n]*watch/.test(all),all.slice(-900));}
  // What is unsent stays, whatever the agent does; what works ends with its window.
  const own=await p.evaluate(()=>{const w=tab.desk.windows().find(w=>w.key==='chat');w.chat.text.value='not sent';return w.id;});
  await p.evaluate(async id=>{const hand=tab.kernel.hand();try{await hand.does('close',{window:id});}finally{hand.end();}},own);const shut=await p.evaluate(id=>!tab.desk.windows().some(w=>w.id===id)&&tab.desk.closed.has(id),own);await p.evaluate(id=>tab.desk.reopened(id).then(()=>{}),own);
  ok('a chat closes with no question, and its unsent words come back',await p.waitForFunction(id=>tab.desk.windows().find(w=>w.id===id)?.chat?.text.value==='not sent',own,{timeout:15000}).then(()=>shut,()=>false),shut);await wait(1500);
  await p.evaluate(()=>{tab.desk.windows().find(w=>w.key==='chat').chat.text.value='';});
  await say('wait on','local events <close> = Fs.open_read("/dev/events")!\nwhile true do local _ = events:read(1000000)! end');await p.waitForFunction(()=>tab.desk.events.waiting.size===1,null,{timeout:20000}).catch(()=>{});const waits=()=>p.evaluate(()=>tab.desk.events.waiting.size);const waited=await waits();await p.evaluate(()=>[...document.querySelectorAll('.window:has(.say) > header > .stop')].find(b=>!b.hidden).click());await rest();
  ok('nobody waits after Stop',waited===1&&await waits()===0,[waited,await waits()]);
  await p.waitForTimeout(6500);await p.reload();await p.waitForSelector('.window.apps',{timeout:30000});
  ok('it is there after a reload, with no question',await panel(/has agents/)&&!await t.ask(),[await all('.window.apps'),await t.ask()]);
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
