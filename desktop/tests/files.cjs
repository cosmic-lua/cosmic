// The window of files, an app of the desktop's own (cmd/cosmic/static/desktop/apps): a file of the same name takes its place, and a change shows at once,
// but for one that does not work. Needs `node desktop/serve.mjs`.
const fs=require('fs'),{start}=require('./agent.cjs');
(async()=>{
  const phone=!!process.env.PHONE,t=await start(process.env.PROF||require('./lib.cjs').dir+'/files'+(phone?'-phone':''),phone?{viewport:{width:402,height:812},isMobile:true,hasTouch:true}:{}),{p,ctx}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const wait=ms=>p.waitForTimeout(ms),until=async(does,want,ms=20000)=>{let got;for(const end=Date.now()+ms;Date.now()<end;await wait(20)){got=await does();if(want(got))return got;}return got;};
  const put=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
  const window=name=>p.locator('.window',{has:p.locator('h2',{hasText:name})}),shows=(w,want)=>until(()=>w.locator('.body').textContent().catch(()=>''),x=>want.test(x));
  const type=async line=>{await p.evaluate(()=>tab.open('terminal'));await t.type(line);};
  const shot=async name=>{if(process.env.SHOTS){await wait(300);await p.screenshot({path:`${process.env.SHOTS}/${name}${phone?'-phone':''}.png`});}};

  await put('big.txt','x'.repeat(1234567));await put('sum.tl','print(1 + 1)\n');await put('.hidden','no');
  const times=[],w=window(/^Files$/);
  for(let i=0;i<3;i++){const began=Date.now();await p.evaluate(()=>tab.open('files'));await shows(w,/sum\.tl/);times.push(Date.now()-began);if(i<2)await w.locator('.close').click();}
  console.log('it shows the files after '+times.join(', ')+' ms');
  const text=await shows(w,/sum\.tl/);ok('it lists the files',/big\.txt1,234,567 bytes/.test(text)&&!/hidden/.test(text),text);
  await put('new.txt','a');ok('a new file shows',/new\.txt1 bytes/.test(await shows(w,/new\.txt/)),await w.innerText());
  const row=name=>w.locator('tr',{hasText:name});await shot('files');
  await row('sum.tl').locator('button',{hasText:'Edit'}).click();ok('Edit opens the editor',await until(()=>p.locator('textarea[data-path="sum.tl"]').count(),x=>x===1)===1);
  await p.evaluate(()=>tab.open('files'));await row('new.txt').locator('button',{hasText:'View'}).click();ok('View shows it',await until(()=>window(/^new\.txt$/).count(),x=>x===1)===1);
  // An agent finds the window, its file, and what it holds.
  const seen=await p.evaluate(async()=>{const w=tab.desk.windows().find(w=>w.key==='files');return {kind:w.kind(),file:w.file,text:(await w.says()).text};});ok('an agent reads it',seen.kind==='files'&&seen.file==='apps/files.tl'&&/sum\.tl/.test(seen.text),seen);

  await type('desk app name=files');ok('its source is there to copy',await until(()=>p.locator('.term').first().innerText(),x=>/"built_in":\s*true/.test(x)&&/Ui\.run/.test(x)).then(x=>/Ui\.run/.test(x)&&/apps\/files\.tl/.test(x)));
  const made=await t.run('local d = require("mcp.desktop")\nlocal got = d.app({name="files"})\nassert(require("cosmic.fs").mkdirs("apps"))\nassert(require("cosmic.fs").write(got.file, (got.text:gsub(\'title = "Files"\', \'title = "Theirs"\'))))\nlocal w = d.open({what="files"})\nprint(got.built_in, d.app({name="files"}).built_in, w.title, #w.problems, pcall(d.app, {name="nope"}))',[true]);
  ok('an agent copies and changes it',/true\s+false\s+Theirs\s+0\s+false/.test(made.said)&&/there is no app nope/.test(made.said)&&made.asked.length<=1,made);await p.evaluate(()=>tab.kernel.remove('apps/files.tl'));await until(()=>w.count(),x=>x===1);
  // The person's own in its place.
  await type('edit apps/files.tl');const area=p.locator('textarea[data-path="apps/files.tl"]');const was=await until(()=>area.inputValue().catch(()=>''),x=>!!x);ok('edit begins with the one that is there',/Ui\.run/.test(was),was);
  const save=async text=>{await p.evaluate(()=>tab.edit('apps/files.tl'));await area.fill(text);const began=await p.evaluate(()=>performance.now());await window(/^apps\/files\.tl$/).locator('button',{hasText:'Save'}).click();return Date.now();};
  await wait(300);const edits=[];
  for(const title of ['Mine','Ours','All']){const began=await save(was.replace('title = "Files"',`title = "${title}"`));await until(()=>window(new RegExp(`^${title}$`)).count(),x=>x===1);edits.push(Date.now()-began);}
  console.log('an edit showed after '+edits.join(', ')+' ms');ok('an edit shows in under a second',Math.max(...edits)<1000,edits);
  const all=window(/^All$/);
  const bad=Date.now();await save(was.replace('commas(file.size)','commas(file.path)'));const said=await shows(all,/as it was before/);console.log(`what is wrong showed after ${Date.now()-bad} ms`);
  ok('one that does not work leaves the window as it was, and says why',/apps\/files\.tl:\d+/.test(said)&&/integer/.test(said)&&/sum\.tl/.test(said),said);await p.evaluate(()=>tab.open('files'));await shot('files-broken');
  await put('later.txt','abc');ok('and that one goes on',/later\.txt3 bytes/.test(await shows(all,/later\.txt/)));
  ok('an agent is told of it',await p.evaluate(()=>tab.desk.windows().find(w=>w.key==='files').problems.join().includes('integer')));
  await save(was);ok('one that works is there again',!/as it was/.test(await until(()=>w.locator('.body').textContent().catch(()=>'as it was'),x=>!/as it was/.test(x)))&&await p.evaluate(()=>!tab.desk.windows().find(w=>w.key==='files').problems.length));

  // What is typed stays while the app is changed.
  for(let i=0;i<14;i++)await put(`many${i}.txt`,'x');await shows(w,/many13/);await p.evaluate(()=>tab.open('files'));
  const find=w.locator('.ui-field input');await find.click();await p.keyboard.type('many1');await shows(w,/^(?!.*sum\.tl)/);
  await put('apps/files.tl',was.replace('title = "Files"','title = "Kept"'));const kept=window(/^Kept$/);await until(()=>kept.count(),x=>x===1);
  ok('what was typed stays, with its caret',await until(()=>kept.locator('tr').count(),x=>x===5)===5&&await kept.locator('.ui-field input').evaluate(x=>x.value==='many1'&&x===document.activeElement),await kept.locator('.body').textContent());
  await p.keyboard.type('3');ok('and typing goes on',await until(()=>kept.locator('tr').count(),x=>x===1)===1,await kept.innerText());
  await kept.locator('button',{hasText:'View'}).click();ok('and its buttons work',await until(()=>window(/^many13\.txt$/).count(),x=>x===1)===1);

  await p.evaluate(()=>tab.kernel.saving);await wait(2600);await p.reload();ok('it is the person\'s after a reload',/many1/.test(await shows(window(/^Kept$/),/many1/)));
  await p.evaluate(()=>tab.kernel.remove('apps/files.tl'));ok('without that file, the desktop\'s own is back',await until(()=>window(/^Files$/).count(),x=>x===1)===1);
  // An app opens nothing without a press, whatever it says of one.
  await put('apps/pushy.tl','local Env = require("cosmic.env")\nlocal Fs = require("cosmic.fs")\nassert(Env.get("COSMIC_WINDOW") == "1")\nfor i = 1, 3 do\n  Fs.stdout:write(([[{"view":%d,"count":%d,"title":"Pushy","open":[{"what":"log"}],"root":{"kind":"button","text":"p"}}]]):format(i, i) .. "\\n")!\nend\nFs.stdin:read(1)!\nFs.stdin:read(1)!\n');
  await p.evaluate(()=>tab.desk.view('apps/pushy.tl',{quiet:true}));await until(()=>window(/^Pushy$/).count(),x=>x===1);await wait(500);ok('an app opens nothing without a press',await window(/^Log$/).count()===0);await window(/^Pushy$/).locator('.close').click();
  // What the version before writes while the next one starts is told to that.
  const keeps=title=>`local Fs = require("cosmic.fs")\nlocal Ui = require("cosmic.ui")\nlocal seen = Fs.read("kept.txt") or ""\nUi.run({ title = "${title}", changed = function(path: string) if path == "kept.txt" then seen = Fs.read("kept.txt") or "" end end, draw = function(): Ui.Node\n  return Ui.column({ Ui.text("kept " .. seen), Ui.button("Add", function() seen = seen .. "a" Fs.write("kept.txt", seen)! end) })\nend })\n`;
  await put('apps/keeps.tl',keeps('One'));await p.evaluate(()=>tab.desk.view('apps/keeps.tl',{quiet:true}));const one=window(/^One$/);await until(()=>one.count(),x=>x===1);
  await p.evaluate(async([text])=>{const w=tab.desk.windows().find(w=>w.name==='One'),add=[...w.node.querySelectorAll('button')].find(b=>b.textContent==='Add');tab.kernel.write('apps/keeps.tl',new TextEncoder().encode(text));for(let i=0;i<6;i++){add.click();await new Promise(ok=>setTimeout(ok,40));}},[keeps('Two')]);
  const two=window(/^Two$/);await until(()=>two.count(),x=>x===1);await wait(400);const had=await p.evaluate(async()=>{await tab.kernel.saving;return new TextDecoder().decode(await tab.kernel.bytes('kept.txt'));});
  ok('nothing done meanwhile is lost',had.length===6&&/^kept aaaaaa/.test(await two.locator('.body').textContent()),[had,await two.locator('.body').textContent()]);await two.locator('.close').click();await wait(300);
  // Of two changes at once the last one stays, and one program runs.
  for(const title of ['A','B','C'])await put('apps/files.tl',was.replace('title = "Files"',`title = "${title}"`));await until(()=>window(/^C$/).count(),x=>x===1);await wait(2500);
  ok('one program is left',await p.evaluate(()=>[...tab.kernel.live].filter(one=>one.agent?.page?.file==='apps/files.tl').length)===1&&await window(/^C$/).count()===1);
  // A folder that another program removed is not brought back by the window's, and one that it left empty stays.
  // The last line does both in one program: a file becomes a folder, and a folder a file.
  const SWAP=`cosmic -e 'local Fs = require("cosmic.fs") Fs.remove("swap")! Fs.mkdirs("swap")! Fs.remove_tree("turn")! Fs.write("turn", "z")!'`;
  await p.evaluate(()=>tab.open('files'));await until(()=>window(/^C$/).count(),x=>x===1);for(const line of ['mkdir -p deep/er/est && echo a > deep/er/est/a.txt && echo b > deep/b.txt','rm -rf deep/er','mkdir -p left && echo c > left/c.txt','rm left/c.txt','rm -rf deep','mkdir -p many && for i in $(seq 300); do echo $i > many/$i.txt; done','cd many','rm *.txt','pwd','cd ..','echo x > swap && mkdir -p turn && echo y > turn/y.txt',SWAP]){await type(line);await t.idle();await wait(400);}
  await put('after.txt','x');await wait(1500);const stays=await p.evaluate(async()=>{await tab.kernel.saving;return [...tab.kernel.files.keys()].filter(x=>/^((deep|left|many|swap|turn)\/|swap$|turn$)/.test(x)).sort();});ok('a folder that was removed stays away',stays.join()==='left/,many/,swap/,turn',stays);const listed=(await window(/^C$/).locator('tr').allTextContents()).join('\n');ok('and the window has the file that took the name of a folder',/(^|\n)turn\d/.test(listed)&&!/swap/.test(listed),listed);
  // One that nobody has opened runs already, knows the files as they are now.
  if(!phone){
    await window(/^C$/).locator('.close').click();await type('rm apps/files.tl');
    const ready=()=>p.evaluate(()=>[...tab.kernel.live].filter(one=>one.agent?.page?.file==='apps/files.tl').length),there=async()=>{await wait(1000);return until(ready,x=>x===1);};
    ok('it runs before it is opened',await there()===1&&await w.count()===0,await ready());ok('and nobody sees it',!await p.evaluate(()=>tab.desk.windows().some(w=>w.name==='Files')));
    await put('later.txt','abc');await wait(500);
    await wait(500);const [ms,seen]=await p.evaluate(()=>{const began=performance.now();tab.open('files');const w=tab.desk.windows().find(w=>w.name==='Files');return [performance.now()-began,w.body.innerText];});
    ok('it shows at once, as the files are now',/later\.txt/.test(seen),seen);console.log(`one that runs already shows after ${ms.toFixed(0)} ms`);
    await w.locator('.close').click();await there();await wait(500);await put('apps/files.tl',was.replace('title = "Files"','title = "D"'));await wait(3500);ok('the person\'s own is not run before they open it',await ready()===0,await ready());
    await type('open files');ok('and is the one that opens',await until(()=>window(/^D$/).count(),x=>x===1)===1);
  }
  // The machines, which what the tab knows stands in for here. The desktop's own window runs its commands, and nobody else's does.
  const m=window(/^Machines$/),ran=want=>until(()=>p.evaluate(()=>self.went.join('|')),x=>want.test(x)),told=async want=>{await p.evaluate(()=>tab.open('log'));return until(()=>window(/^Log$/).textContent(),x=>want.test(x));};
  const shown=want=>until(()=>m.locator('.app').textContent().catch(()=>''),x=>want.test(x)),again=async()=>{if(phone)await p.evaluate(()=>tab.open('machines'));};
  await p.evaluate(()=>{self.went=[];const line=tab.front().constructor.prototype,{enter}=line;line.enter=function(line){if(/^cosmic tail/.test(line))self.went.push(line);else return enter.call(this,line);};});
  await p.evaluate(()=>tab.open('machines'));await m.getByRole('button',{name:'Join a tailnet'}).click();ok('a press joins',await ran(/up$/)==='cosmic tailscale up',await ran(/up$/));
  await p.evaluate(()=>{const one=(name,more)=>({name,address:'100.64.0.7',os:'linux',user:'me',online:true,open:name+'/',exit:'',line:'',...more});
   tab.desk.machines=async()=>({joined:true,exit:'',machines:[one('nas'),one('away',{online:false,open:''}),one('out',{exit:'offered',line:'cosmic tailscale up --exit-node=out'}),{name:'odd',about:'a site of the tailnet',online:true,exit:'',line:'',open:''}]});tab.open('machines');});
  const seeing=await shown(/nas/);await shot('machines');ok('the machines show, at once',/nas100\.64\.0\.7  linux  meOpenaway.*Use as exit.*odda site of the tailnet/.test(seeing),seeing);
  await m.getByRole('button',{name:'Use as exit'}).click();ok('a press takes the exit node',/exit-node=out$/.test(await ran(/exit/)),await ran(/exit/));
  await again();await m.getByRole('button',{name:'Open'}).first().click();ok('its site opens, and nobody is asked',/nas/.test(await until(()=>p.locator('.window.front .tools input').inputValue().catch(()=>''),x=>/nas/.test(x)))&&await p.locator('#ask').isHidden());
  // Off the tailnet the exit node stays until a press ends it, which shows before the next look of the window's own.
  const off=exit=>p.evaluate(exit=>{tab.desk.machines=async()=>({joined:false,exit,machines:[]});},exit);
  await off('out');await p.evaluate(()=>tab.open('machines'));await shown(/^outthe exit node/);await off('');const pressed=Date.now();await m.getByRole('button',{name:'Stop as exit'}).click();
  const ended=await shown(/Join a tailnet/);ok('a press ends the exit node, and joins nothing',/Join/.test(ended)&&Date.now()-pressed<3000&&await p.evaluate(()=>self.went.length)===2,[ended,Date.now()-pressed]);
  await p.evaluate(()=>{tab.desk.machines=async()=>({joined:true,exit:'',machines:[{name:'out',online:true,open:'',exit:'offered',line:'cosmic tailscale up --exit-node=out'}]});});
  await put('apps/machines.tl',fs.readFileSync(require('path').join(__dirname,'../apps/machines.tl'),'utf8').replace('title = "Machines"','title = "M2"'));
  const mine=window(/^M2$/);await until(()=>mine.count(),x=>x===1);if(phone)await p.evaluate(()=>tab.open('machines'));await mine.getByRole('button',{name:'Use as exit'}).click();
  ok("the person's own runs no command, and says so",/type cosmic tailscale up --exit-node=out in a terminal/.test(await told(/in a terminal/))&&await p.evaluate(()=>self.went.length)===2,await p.evaluate(()=>self.went));
  // The log is one too: a new line shows at once, above the others, and an agent reads the same.
  await p.evaluate(()=>{tab.open('log');});const l=window(/^Log$/);await shows(l,/in a terminal/);const at=Date.now();await p.evaluate(()=>tab.kernel.hand().act('app',{name:'log'}));
  const top=await until(()=>l.locator('.ui-text').first().textContent(),x=>/read the app log/.test(x));ok('a new line of the log shows at once',/read the app log/.test(top)&&Date.now()-at<3000,[top,Date.now()-at]);
  const logged=await p.evaluate(async()=>(await tab.kernel.hand().act('log',{})).lines.at(-1));ok('an agent reads the log',/\d/.test(logged.at)&&/read the app log/.test(logged.text),logged);await shot('log');
  // A file is shown by an app as well, two at once, and as it is now. A link leads to the file beside it.
  await put('d/a b.md','# One\n\n[to the other](c%20d.txt)\n');await put('d/c d.txt','first');await p.evaluate(()=>tab.desk.view('d/a b.md'));const md=window(/^d\/a b\.md$/),txt=window(/^d\/c d\.txt$/);
  await shows(md,/to the other/);await md.locator('.link').click();ok('a link opens the file beside it',/first/.test(await shows(txt,/first/)));
  await put('d/c d.txt','second');ok('a file that changes is shown anew',/second/.test(await shows(txt,/second/)));await put('d/a b.md','# Two');ok('and Markdown too',/Two/.test(await shows(md,/Two/)));
  await put('long.txt','x'.repeat(3<<20));await p.evaluate(()=>tab.desk.view('long.txt'));const cut=await shows(window(/^long\.txt$/),/The rest is not shown: the file has 3145728 bytes/);ok('a long file is cut, and says so',/The rest/.test(cut),cut.slice(-200));
  console.log(n+' checks');await ctx.close();process.exit();
})().catch(e=>{console.log('ERROR',e.stack);process.exit(1);});
