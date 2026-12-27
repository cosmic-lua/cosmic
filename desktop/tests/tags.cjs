// The row of commands under a window's title: for a kind of window by the person's file, for one window by `+`, and by its settings.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/tags';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t,wait=ms=>p.waitForTimeout(ms);await t.idle();
const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),row=key=>p.evaluate(key=>{const w=tab.desk.windows().find(w=>w.key===key);return [...w.node.querySelectorAll('.tags button')].map(one=>one.textContent).join(' | ');},key);
const until=async(does,want)=>{let got;for(let i=0;i<50;i++){got=await does();if(got===want)return;await wait(100);}assert.equal(got,want);},id=key=>p.evaluate(key=>tab.desk.windows().find(w=>w.key===key).id,key);
const at=(key,within)=>p.evaluateHandle(([key,within])=>tab.desk.windows().find(w=>w.key===key).node.querySelector(within),[key,within]);
// A row that has just come takes no press.
const press=async(key,text)=>{await wait(550);await p.evaluate(key=>tab.desk.front(tab.desk.windows().find(w=>w.key===key)),key);const all=await p.evaluateHandle(([key,text])=>[...tab.desk.windows().find(w=>w.key===key).node.querySelectorAll('.tags button')].find(one=>one.textContent===text),[key,text]);await all.asElement().click();};
const types=async(key,text,end)=>{await p.evaluate(key=>tab.desk.front(tab.desk.windows().find(w=>w.key===key)),key);await (await at(key,'.tag')).asElement().click();const field=p.locator('.tags input');await field.waitFor();await field.fill(text);await p.keyboard.press(end);await field.waitFor({state:'detached'});};
await file('sub/my notes.md','one two three\n');await file('.config/cosmic/settings','*.md: tag wc -w $file; cat $file | sort; Settings\nterminal: tag echo hi; wc $file\n');
// The person's file gives each kind of window its row, also one that is open. A command for a file is only where there is one.
await until(()=>row('terminal 1'),'echo hi');await p.evaluate(()=>tab.edit('sub/my notes.md'));const key='edit sub/my notes.md';await until(()=>row(key),"wc -w 'my notes.md' | cat 'my notes.md' | sort | Settings");
// A press runs just what the button says, beside the file, on what stands in the editor.
await p.locator('textarea[data-path="sub/my notes.md"]').fill('one two');await press(key,"wc -w 'my notes.md'");await wait(700);await t.idle();assert.match(await t.text(),/\(cd ~\/sub && wc -w 'my notes\.md'\)\s+2 my notes\.md/);
await press('terminal 1','echo hi');await wait(400);await t.idle();assert.match(await t.text(),/\$ echo hi\s+hi/);
// One of a terminal runs where that stands, and two presses are two lines.
await t.run('cd sub');await types('terminal 1','pwd; sleep 1','Enter');await until(()=>row('terminal 1'),'pwd | sleep 1');await wait(600);await press('terminal 1','pwd');await wait(500);await t.idle();assert.match(await t.text(),/~\/sub \$ pwd\s+\S*\/sub\s/);
const terms=()=>p.evaluate(()=>tab.desk.windows().filter(w=>w.terminal).length),before=await terms();await p.evaluate(()=>{const all=[...tab.desk.windows().find(w=>w.key==='terminal 1').node.querySelectorAll('.tags button')];all[1].click();all[0].click();});await until(terms,before+1);await until(()=>p.evaluate(()=>/cd ~\/sub && pwd/.test(tab.desk.windows().filter(w=>w.terminal&&w.key!=="terminal 1").map(w=>w.node.innerText).join())),true);await wait(1500);await t.idle();
await p.evaluate(()=>tab.desk.windows().filter(w=>w.terminal&&w.key!=="terminal 1").forEach(w=>w.shut()));await t.run('cd');await types('terminal 1','echo hi','Enter');
// `Settings` opens the file of this window's settings.
await press(key,'Settings');const mine=await id(key);await p.locator(`textarea[data-path="/dev/windows/${mine}/settings"]`).waitFor();assert.match(await p.locator(`textarea[data-path="/dev/windows/${mine}/settings"]`).inputValue(),/^tag wc -w \$file; cat \$file \| sort; Settings/m);
await p.evaluate(()=>tab.desk.windows().find(w=>w.key.endsWith('/settings')).shut());
// `+` is for one window alone: Escape leaves it, and Enter keeps it, over a reload too, also where it has none.
await types(key,'rm x','Escape');await until(()=>row(key),"wc -w 'my notes.md' | cat 'my notes.md' | sort | Settings");
await types(key,"ls; echo 'a;b'",'Enter');await until(()=>row(key),"ls | echo 'a;b'");await types('terminal 1','','Enter');await until(()=>row('terminal 1'),'');
// What a program sets does not take the field from the person, nor a press that was meant for what stood there.
await p.evaluate(key=>tab.desk.front(tab.desk.windows().find(w=>w.key===key)),key);await (await at(key,'.tag')).asElement().click();const field=p.locator('.tags input');await field.fill('wc $f');await file('.config/cosmic/settings','*.md: tag date\n');await wait(700);assert.equal(await field.inputValue(),'wc $f');await field.press('Escape');await until(()=>row(key),"ls | echo 'a;b'");
await wait(3000);await p.reload();await t.idle();await until(()=>row(key),"ls | echo 'a;b'");await until(()=>row('terminal 1'),'');
// A program sets it as any other setting.
await t.run(`echo 'tag date' > /dev/windows/${mine}/settings`);await until(()=>row(key),'date');
await t.run(`echo 'tag echo new' > /dev/windows/${mine}/settings`);await p.evaluate(key=>{const w=tab.desk.windows().find(w=>w.key===key);return new Promise(done=>{const look=()=>{const one=w.node.querySelector('.tags button');if(one.textContent!=='echo new')return setTimeout(look,5);one.click();done();};look();});},key);await wait(800);await t.idle();assert.doesNotMatch(await t.text(),/\$ .*echo new\)?\s*new/);
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
