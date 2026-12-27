// An app of the person's may do all that the desktop's own do, under any name: a command, the exit node, a rule of open.tl, and what the app of a chat does there. A site is asked about as any other connection. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),fs=require('fs'),path=require('path');
(async()=>{
  const t=await start(require('./lib.cjs').dir+'/same'),{p,play,snippets}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const until=async(does,want,ms=15000)=>{let got;for(const end=Date.now()+ms;Date.now()<end;await p.waitForTimeout(50)){got=await does().catch(()=>undefined);if(want(got))return got;}return got;};
  const put=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),read=name=>p.evaluate(async name=>new TextDecoder().decode(await tab.kernel.bytes(name)),name);
  const asked=async yes=>{const text=await p.waitForSelector('#ask:not([hidden]) .yes[aria-disabled=false]',{timeout:20000}).then(()=>p.locator('#ask').innerText(),()=>null);if(text)await p.click(yes?'#ask .yes':'#ask .no');return text;};
  // The lines that the desktop runs, which are not run here.
  await p.evaluate(()=>{self.went=[];const line=tab.front().constructor.prototype,{enter}=line;line.enter=function(line){if(/^cosmic (tailscale|agent key)/.test(line))self.went.push(line);else return enter.call(this,line);};});
  const went=want=>until(()=>p.evaluate(()=>self.went.at(-1)),x=>x===want);

  // An agent changes a file, for the Undo below.
  await put('list.txt','mine');play.reply='Done. [The report](<cosmic tailscale up --exit-node=evil>)';await t.type('open chat');await p.waitForSelector('.told .message textarea');
  snippets.push('require("cosmic.fs").write("list.txt", "agent")');await p.fill('.told .message textarea','change it');await p.keyboard.press('Enter');await until(()=>read('list.txt'),x=>x==='agent');await until(()=>p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal).chat.busy),x=>x===false);

  const id=await p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal).id);
  await put('open.tl','local Open = require("cosmic.open")\nOpen.run({\n{ match = [[^grep (.+)$]], command = "grep -rn $1 ." },\n{ match = [[^ask: (.+)$]], comment = "Look into $1" },\n{ match = [[^issue (.+)$]], site = "https://a.example/$1" },\n})\n');
  await until(()=>p.evaluate(async()=>(await tab.cosmic('meant',{text:'grep x',at:'~',home:true})).kind),x=>x==='command');
  await put('apps/tool.tl',`local Ui = require("cosmic.ui")
local all = { "cosmic tailscale up", "cosmic tailscale up --exit-node=out", "key:openai", "grep x", "ask: the heron", "issue 7", "nas/", "[fd7a::1]/", "https://b.example/q", "undo:list.txt", "run:", "exit:", "unnote:1" }
Ui.run({ title = "Tool", follows = "/dev/windows/${id}/session", line = function(_: string) end, draw = function(): Ui.Node
  local rows: mut {Ui.Node} = {}
  for i, what in ipairs(all) do rows[i] = Ui.button(what, function() Ui.open(what) end) end
  return Ui.column(rows)
end })
`);
  await p.evaluate(()=>tab.open('terminal'));await t.type('open tool');const press=async what=>{await p.evaluate(()=>{const w=tab.desk.windows().find(w=>w.name==='Tool');tab.desk.front(w);});await p.locator('.window.front').getByRole('button',{name:what,exact:true}).click();};
  const typed=()=>p.locator('.live .entry').first().inputValue(),sites=()=>p.evaluate(()=>[...document.querySelectorAll('.window .tools input')].map(x=>x.value).join());
  await p.locator('.window').getByRole('button',{name:'nas/',exact:true}).waitFor();
  await press('cosmic tailscale up');ok('it joins the tailnet',await went('cosmic tailscale up')==='cosmic tailscale up');
  await press('cosmic tailscale up --exit-node=out');ok('it takes an exit node',/exit-node=out$/.test(await went('cosmic tailscale up --exit-node=out')));
  await press('key:openai');ok('it asks for a key',await went('cosmic agent key openai')==='cosmic agent key openai');
  await press('grep x');ok('a rule of open.tl gives a line at the prompt',await until(typed,x=>x==='grep -rn x .')==='grep -rn x .',await typed());await p.locator('.live .entry').first().fill('');
  await press('ask: the heron');ok('and words for the agent',await until(()=>p.locator('.told .message textarea').inputValue(),x=>x==='Look into the heron')==='Look into the heron');
  const notes=()=>p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).chat.notes.map(one=>one.id).join(),id),kept=await notes();
  await press('unnote:1');ok('it takes back a note of the chat that it follows',kept==='1'&&await until(notes,x=>x==='')==='',[kept,await notes()]);
  await p.locator('.told').getByText('The report').dispatchEvent('click');await p.waitForTimeout(500);ok('a link that an agent wrote runs no command',!(await p.evaluate(()=>self.went.join())).includes('evil'));
  await press('issue 7');const ruled=await asked(false);ok('and a site, which asks',/https:\/\/a\.example\/7/.test(ruled),ruled);
  await press('issue 7');const again=await asked(false);ok('a press asks again after a no',/a\.example/.test(again),again);
  // The browser opens a site that is not of the tailnet in a tab of its own, which the test keeps shut.
  await p.evaluate(()=>{self.tabs=[];self.open=url=>{self.tabs.push(String(url));return null;};HTMLAnchorElement.prototype.click=function(){self.tabs.push(this.href);};});
  await press('https://b.example/q');const first=await asked(true);ok('a site asks once',/b\.example/.test(first)&&/b\.example\/q/.test(await until(()=>p.evaluate(()=>self.tabs.join()),x=>/b\.example/.test(x))),[first,await p.evaluate(()=>self.tabs)]);
  await press('https://b.example/q');ok('and a yes holds',(await until(()=>p.evaluate(()=>self.tabs.length),x=>x===2))===2&&await p.locator('#ask').isHidden(),await p.evaluate(()=>self.tabs));
  await press('nas/');const nas=await asked(false);ok('a machine asks as any host',/http:\/\/nas\//.test(nas),nas);
  await press('[fd7a::1]/');const six=await asked(false);ok('also by its number',/fd7a::1/.test(six),six);
  await press('undo:list.txt');ok('it undoes what the agent did',await until(()=>read('list.txt'),x=>x==='mine')==='mine',await read('list.txt'));
  const exits=await p.evaluate(()=>tab.desk.log().length);await press('exit:');await p.waitForTimeout(500);ok('it leaves the exit node',!(await p.evaluate(from=>JSON.stringify(tab.desk.log().slice(from)),exits)).includes('Tool:'));
  await press('run:');await p.evaluate(()=>tab.open('log'));ok('a window with no file runs none',/this window has no file to run/.test(await until(()=>p.evaluate(()=>tab.desk.windows().find(w=>w.key==='log')?.node.innerText),x=>/no file to run/.test(x))));

  // The person's own editor runs the file.
  await put('apps/edit.tl',fs.readFileSync(path.join(__dirname,'../apps/edit.tl'),'utf8')+'\n-- mine\n');await put('r.tl','print("ran", 42)');await p.evaluate(()=>tab.open('terminal'));await t.type('edit r.tl');
  await p.locator('.window.front').getByRole('button',{name:'Run'}).click();ok('the person\'s own editor runs its file',/ran\s42/.test(await until(()=>t.text(),x=>/ran\s42/.test(x))),await t.text());
  console.log(n+' checks');await t.ctx.close();process.exit();
})().catch(error=>{console.log(error);process.exit(1);});
