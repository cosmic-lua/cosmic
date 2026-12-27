// The windows as files, /dev/windows/ID: in the shell, in a pipe, in a program, and for an agent.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{
const d=L.dir+'/windows';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();
/** The ids of the windows, in the order in which they came; and what a line prints, without the desktop's own hints beside it. */
const came=[],ids=async()=>{const all=await p.evaluate(()=>tab.desk.windows().map(w=>w.id));came.push(...all.filter(id=>!came.includes(id)));return came.filter(id=>all.includes(id));},run=async line=>{await p.locator('.live .entry').first().focus();let said=await t.run(line,20000);for(const hint of await p.locator('.term .hint').allInnerTexts())said=said.replace(hint.trim(),'');return said.slice(said.indexOf('\n')+1).replace(/\n\s*~ \$ \s*$/,'').trim();};
const lists=async()=>{const all=/^[a-z][a-z0-9]{3}(\s+[a-z][a-z0-9]{3})*$/m.exec(await run('ls /dev/windows'))[0].split(/\s+/);return came.filter(id=>all.includes(id)).concat(all.filter(id=>!came.includes(id)));};
const edits=async name=>{await run(`echo 'hello from ${name}' > ${name}`);await p.evaluate(name=>tab.edit(name),name);await p.waitForFunction(name=>document.querySelector(`textarea[data-path="${name}"]`)?.value,name);return (await ids()).at(-1);};
const [main]=await ids(),one=await edits('one.txt'),two=await edits('two.txt');
// The shell was there before the windows, and hears of them.
assert.deepEqual(await lists(),[main,one,two]);
assert.equal(await run(`cat /dev/windows/${one}/body`),'hello from one.txt');
assert.equal(await run('grep -l "from two.txt" /dev/windows/*/body | grep -v '+main),`/dev/windows/${two}/body`);
assert.equal(await run(`cat /dev/windows/${one}/body /dev/windows/${two}/body | wc -l`),'2');
const row=async id=>JSON.parse((await run(`cat /dev/windows/${id}/ctl | tr -d '\\n'`)).replace(/\n/g,''));
{const {title,file}=await row(one);assert.deepEqual([title,file],['one.txt','one.txt']);}
// What is written is done once the write is.
await run(`echo place 40 50 500 300 > /dev/windows/${one}/ctl`);const {x,y,width,height}=await row(one);assert.deepEqual([x,y,width,height],[40,50,500,300]);
// Who moved a window is told, once it rests, and which one is in front.
{const told=async(act,kinds=['front','placed','resized'])=>{const from=await p.evaluate(()=>tab.desk.events.count);await act();await p.waitForTimeout(500);return p.evaluate(([from,kinds])=>kinds.flatMap(kind=>tab.desk.events.all.get(kind)).filter(({n})=>n>from).sort((a,b)=>a.n-b.n).map(({n,...one})=>one),[from,kinds]);};
const ctl=line=>()=>run(`echo ${line} > /dev/windows/${one}/ctl`);
const at={x:60,y:50,width:500,height:300};
assert.deepEqual(await told(ctl('place 60 50 500 300'),['placed']),[{what:'placed',window:one,...at,by:'program'}]);
assert.deepEqual(await told(ctl('place 60 50 500 300'),['placed']),[],'the same place is no move');
await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),main);
assert.deepEqual(await told(()=>p.evaluate(id=>{const w=tab.desk.windows().find(w=>w.id===id);tab.desk.front(w);tab.desk.front(w);},one)),[{what:'front',window:one,title:'one.txt'}],'one is told once');
const title=await p.locator('.window.front h2').boundingBox();
assert.deepEqual(await told(async()=>{await p.mouse.move(title.x+5,title.y+5);await p.mouse.down();await p.mouse.move(title.x+25,title.y+35,{steps:4});await p.mouse.up();}),[{what:'placed',window:one,...at,x:80,y:80,by:'person'}]);
const box=await p.locator('.window.front').boundingBox();
const [sized,...more]=await told(async()=>{await p.mouse.move(box.x+box.width-4,box.y+box.height-4);await p.mouse.down();await p.mouse.move(box.x+box.width+36,box.y+box.height+16,{steps:4});await p.mouse.up();});
assert.deepEqual([sized,more],[{what:'placed',window:one,x:80,y:80,width:540,height:320,by:'person'},[]],'a corner');
assert.deepEqual(await told(()=>p.evaluate(async id=>{const hand=tab.kernel.hand();try{await hand.does('place',{window:id,x:80,y:80,width:600,height:360});}finally{hand.end();}},one)),[{what:'placed',window:one,x:80,y:80,width:600,height:360,by:'program'}],'a program after a corner');
const size=p.viewportSize(),was=await p.evaluate(()=>tab.desk.size());
await p.locator('.window.front h2').dblclick();await p.waitForTimeout(400);
assert.deepEqual(await told(()=>p.setViewportSize({width:size.width-100,height:size.height})),[{what:'placed',window:one,x:0,y:0,width:was.width-100,height:was.height,by:'layout'},{what:'resized',width:was.width-100,height:was.height}]);
assert.deepEqual((await told(async()=>{for(const less of [80,60,40,20,0])await p.setViewportSize({width:size.width-less,height:size.height});})).map(({what})=>what).sort(),['placed','resized'],'many steps are one move');
await p.locator('.window.front h2').dblclick();await p.waitForTimeout(400);
// A phone shows one window alone, which nobody places.
assert.deepEqual((await told(()=>p.setViewportSize({width:390,height:780}))).map(({what})=>what),['resized']);
assert.deepEqual((await told(()=>p.setViewportSize(size))).map(({what})=>what),['resized']);
// A program reads them as lines.
await run('cat /dev/events > seen.txt &');await run(`echo place 40 50 500 300 > /dev/windows/${one}/ctl`);await p.waitForTimeout(500);
assert.match(await run('grep placed seen.txt'),/"what":"placed"/);await run('kill %1');}
// In percent of the desktop, by the shell's own window too, and by the scripts of the guide.
const room=await p.evaluate(()=>tab.desk.size()),half=Math.round(room.width/2);
await run(`echo place 50% 0 50% 100% > /dev/windows/${one}/ctl`);{const {x,y,width,height}=await row(one);assert.deepEqual([x,y,width,height],[half,0,half,room.height]);}
assert.equal(await run('echo $WINDOWID'),String(main));
const guide=fs.readFileSync(__dirname+'/../../cmd/cosmic/static/desktop/guide.md','utf8'),script=has=>guide.match(/```sh\n[^`]*```/g).find(block=>block.includes(has)).slice(6,-4),box=async id=>{const {x,y,width,height}=await row(id);return [x,y,width,height];};
const script_runs=async(name,text)=>{await p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);return run('. ./'+name);};
assert.equal(await script_runs('columns.sh',script('for window')),'');{const third=Math.round(room.width*.33);for(const [i,id] of [main,one,two].sort().entries()){const [x,y,width,height]=await box(id);assert.deepEqual([x,y,width,height],[Math.round(room.width*i*.33),0,third,room.height]);}}
const before=await box(main);assert.equal(await script_runs('fills.sh',script('.place')),'');assert.deepEqual(await box(main),[0,0,room.width,room.height]);
await run('cat .place > /dev/windows/$WINDOWID/ctl');assert.deepEqual(await box(main),before);
// A label stands behind the title of a window, which stays what it was.
await run('echo label build > /dev/windows/$WINDOWID/ctl');{const {title,label}=await row(main);assert.deepEqual([title,label],['Terminal','build']);}assert.equal(await run(`grep -l '"label":"build"' /dev/windows/*/ctl`),`/dev/windows/${main}/ctl`);
assert.equal(await p.locator('.window.first h2').textContent(),'Terminal (build)');
await run('echo label > /dev/windows/$WINDOWID/ctl');assert.equal((await row(main)).label,undefined);assert.equal(await p.locator('.window.first h2').textContent(),'Terminal');
// `run` asks for the terminal in front, which puts it there, so this line is waited for by its words. Where the terminal begins
// another part, its text has a line's end more.
await p.locator('.live .entry').first().focus();await t.type(`echo front > /dev/windows/${one}/ctl; grep -l '"front":true' /dev/windows/*/ctl; echo fronted`);await p.waitForFunction(()=>/^fronted$/m.test(document.querySelector('.term').innerText));
assert.match(await t.text(),new RegExp(`^/dev/windows/${one}/ctl\n+fronted$`,'m'));await t.idle();
for(const [line,why] of [[`echo nonsense > /dev/windows/${one}/ctl`,/no such line, "nonsense"/],[`echo place 1 2 3 x > /dev/windows/${one}/ctl`,/"x" is no size/],[`echo close > /dev/windows/${main}/ctl`,/the first terminal stays/],[`echo x > /dev/windows/${main}/body`,/a terminal is only read here/],[`echo save > /dev/windows/${main}/ctl`,/only an editor is saved/],['cat /dev/windows/99/ctl',/No such file/]]){const said=await run(line+' || echo failed');assert.match(said,why,line);assert.match(said,/failed$/,line);}
// In a program of its own, and in a child that shares its worker.
assert.match(await run(`cosmic -e 'print(require("cosmic.fs").read("/dev/windows/${two}/body"))'`),/^hello from two/);
await run(`echo 'local Fs, Proc, Child = require("cosmic.fs"), require("cosmic.proc"), require("cosmic.child") local word = ... if word == "in" then local f = Fs.open_write("/dev/windows/${two}/ctl")! f:write("place 60 70 400 300")! f:close()! print(Fs.read("/dev/windows/${two}/body")!) else local argv, env, fds = Proc.relaunch_command({ "in" }) local ran = Child.run(argv!, { env = env, fds = fds, timeout_ns = 9000000000 })! print(ran.code) end' > child.tl`);
const childs=await run('cosmic child.tl');assert.match(childs,/^hello from two[^]*\n0$/,childs);assert.equal((await row(two)).x,60);
// The text of an editor is another, in parts as they are written, kept by `save`, and Undo brings the old one back.
const area=p.locator('textarea[data-path="two.txt"]');
await run(`(echo 'né w'; echo more) > /dev/windows/${two}/body`);assert.equal(await area.inputValue(),'né w\nmore\n');assert.equal(await run('cat two.txt'),'hello from two.txt');
assert(await p.evaluate(()=>document.activeElement.closest('.term')),'the caret stays in the terminal');
assert.equal(await run(`tr a-z A-Z < /dev/windows/${two}/body > /dev/windows/${two}/body; echo save > /dev/windows/${two}/ctl; cat two.txt`),'Né W\nMORE');
await run(`: > /dev/windows/${two}/body`);assert.equal(await area.inputValue(),'');
await area.focus();for(let i=0;i<9&&await area.inputValue()!=='hello from two.txt\n';i++)await p.keyboard.press('ControlOrMeta+z');assert.equal(await area.inputValue(),'hello from two.txt\n');
await run(`echo save > /dev/windows/${two}/ctl`);
// A drawing is drawn once all of it is there.
const drawn=await p.evaluate(async()=>{const agent=tab.kernel.hand();try{return (await agent.act('draw',{title:'Sums',html:'<p>one</p>'})).window;}finally{agent.end();}});
await run(`(echo '<h1>Sums</h1>'; echo '<p>two</p>') > /dev/windows/${drawn}/body; cat /dev/windows/${drawn}/body`).then(said=>assert.match(said,/# Sums\s+two/));await run(`echo close > /dev/windows/${drawn}/ctl`);
// Both ways at once is refused, and leaves the shell be; a page is read as its text.
assert.match(await run(`cat <> /dev/windows/${two}/ctl || echo failed`),/not both[^]*failed$/);
await run(`echo '<h1>Orders</h1><p>17 are <b>open</b></p>' > page.html`);await run('open page.html');const page=(await ids()).at(-1);assert.match(await run(`cat /dev/windows/${page}/body`),/# Orders\s+17 are \*\*open\*\*/);await run(`echo close > /dev/windows/${page}/ctl`);
// A text that is not saved stays with its window when that closes, and is there when it opens again.
await p.locator('textarea[data-path="one.txt"]').fill('new words');assert.equal(await run(`cat /dev/windows/${one}/body`),'new words');assert.equal(await run(`echo close > /dev/windows/${one}/ctl && cat /dev/windows/${one}/body`),'new words');await run(`open ${one}`);await p.waitForFunction(()=>document.querySelector('textarea[data-path="one.txt"]')?.value==='new words');
assert.equal(await run(`echo close > /dev/windows/${two}/ctl && echo closed`),'closed');assert.deepEqual(await ids(),[main,one]);assert.deepEqual(await lists(),[main,one]);
// What happens comes as lines, while the shell goes on: the rest of a pipe works, and Ctrl-C ends it.
await t.type(`cat /dev/events | grep opened | tr a-z A-Z`);await p.waitForTimeout(300);await p.evaluate(()=>tab.edit('three.txt'));await p.waitForFunction(()=>/"WHAT":"OPENED".*THREE.TXT/.test(document.querySelector('.term').innerText));
await p.locator('.live .entry').first().focus();await p.keyboard.press('Control+c');await t.idle(5000);assert.equal(await run('echo free'),'free');assert.match(await run('echo x > /dev/events || echo failed'),/failed$/);
// An agent reads the person's terminal by it, with no key in what it reads.
await run('echo sk-or-v1-0123456789abcdef0123456789abcdef');
const said=await p.evaluate(async line=>{const agent=tab.kernel.hand();try{return await agent.act('shell',{line});}finally{agent.end();}},`cat /dev/windows/${main}/body`);
const heard=await p.evaluate(async()=>{const agent=tab.kernel.hand();try{await tab.kernel.write('news.txt',new TextEncoder().encode('x'));return await agent.act('shell',{line:'grep -m1 news.txt /dev/events'});}finally{agent.end();}});assert.match(heard.output,/"what":"file","path":"news.txt"/);
assert.equal(said.status,0);assert.match(said.output,/hello from one/);assert(!/0123456789abcdef/.test(said.output),said.output);
// What an agent saves leaves the old text.
const kept=await p.evaluate(async()=>{const agent=tab.kernel.hand(),line=line=>agent.act('shell',{line});try{const {window}=await agent.act('open',{what:'two.txt'});await tab.edit('two.txt');const id=tab.desk.windows().find(w=>w.key==='edit two.txt').id;
  document.activeElement.blur();await line(`echo agents > /dev/windows/${id}/body; echo save > /dev/windows/${id}/ctl`);const free=document.activeElement===document.body;
  const reads=line('grep -m1 nothing-like-it /dev/events > /dev/null');await new Promise(done=>setTimeout(done,500));tab.desk.events.tell('file',{path:'nothing-like-it'});await reads;
  // What comes while nobody reads is told to the next that does.
  tab.desk.events.tell('file',{path:'between-two'});await line('grep -m1 between-two /dev/events');
  return {free,old:(await line('cat .old/two.txt')).output,now:(await line('cat two.txt')).output};}finally{agent.end();}});
// What the person typed in it is theirs, so an agent that writes the file next leaves it in .old/.
await area.fill('typed by hand');await p.evaluate(async()=>{const agent=tab.kernel.hand(),line=line=>agent.act('shell',{line});try{const id=tab.desk.windows().find(w=>w.key==='edit two.txt').id;await line(`echo save > /dev/windows/${id}/ctl`);await line('echo again > two.txt');}finally{agent.end();}});assert.equal(await p.evaluate(async()=>{for(let i=0;i<30;i++){const old=new TextDecoder().decode(await tab.kernel.bytes('.old/two.txt'));if(/hand/.test(old))return old;await new Promise(done=>setTimeout(done,100));}}),'typed by hand');
assert.match(kept.old,/hello from two/);assert.match(kept.now,/^agents/);assert(kept.free,JSON.stringify(kept));
// What runs in a window is told there, and ended there: a line of a terminal, and what was left behind its prompt.
const other=await p.evaluate(async()=>{await tab.open('another');return tab.desk.windows().find(w=>w.terminal&&!w.main).id;}),second=p.locator('.window.front .live .entry');await second.waitFor();
for(const [line,runs] of [['sleep 600','sleep 600'],[`cosmic -e 'while true do end' &`,`cosmic -e 'while true`],['sleep 600 & sleep 500','sleep 600 & sleep 500, sleep 600'],['(sleep 600; echo no) &','(']]){
  await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),other);await second.fill(line);await second.press('Enter');await p.waitForFunction(([id,runs])=>tab.desk.runs(tab.desk.windows().find(w=>w.id===id)).join(', ').startsWith(runs),[other,runs]);
  await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.main)));const read=async()=>JSON.parse(await p.evaluate(async id=>{const agent=tab.kernel.hand();try{return JSON.stringify(agent.rows().find(w=>w.window===id));}finally{agent.end();}},other));
  const told=await read();assert(told.runs?.startsWith(runs),JSON.stringify(told));await p.evaluate(async id=>{const agent=tab.kernel.hand();try{await agent.act('shell',{line:`echo stop > /dev/windows/${id}/ctl`});}finally{agent.end();}},other);
  await p.waitForFunction(id=>!tab.desk.runs(tab.desk.windows().find(w=>w.id===id)).length,other);assert.equal((await read()).runs,undefined);
}
// A job is told with no secret in it, and one that is no text at all harms nothing.
await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),other);await second.fill("env DB_PASSWORD='correct horse battery' sleep 600 & sh -c 'sleep 601' $'\\xff' &");await second.press('Enter');await p.waitForFunction(id=>tab.desk.runs(tab.desk.windows().find(w=>w.id===id)).length===2,other);
const both=await p.evaluate(id=>tab.desk.runs(tab.desk.windows().find(w=>w.id===id)).join(),other);assert(!/correct|horse|battery/.test(both)&&/sleep 601/.test(both),both);await p.evaluate(id=>tab.desk.stop(tab.desk.windows().find(w=>w.id===id)),other);
// A line that lasts has Stop in the title line, and one that ends at once has none.
const halt=p.locator('.window.front > header > .stop');await p.evaluate(()=>{const stop=document.querySelector('.window.front > header > .stop');self.seen=0;self.sees=new MutationObserver(()=>{if(!stop.hidden)seen++;});sees.observe(stop,{attributes:true});});
await second.fill('echo soon');await second.press('Enter');await p.waitForTimeout(1500);assert.equal(await p.evaluate(()=>{sees.disconnect();return seen;}),0);
await second.fill('sleep 3 &');await second.press('Enter');await halt.waitFor({timeout:2500});await halt.waitFor({state:'hidden',timeout:5000});
await second.fill('sleep 602');await second.press('Enter');await halt.waitFor({timeout:5000});assert.match(await halt.getAttribute('title'),/^Ends sleep 602$/);await halt.click();await halt.waitFor({state:'hidden',timeout:5000});
// One that asks is stopped too, and the next line is a command again.
await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),other);await second.fill('cosmic agent key anthropic');await second.press('Enter');const asks=yes=>p.waitForFunction(yes=>!!document.querySelector('.window.front .live input[type=password]')===yes,yes);await asks(true);
await p.evaluate(id=>tab.desk.stop(tab.desk.windows().find(w=>w.id===id)),other);await asks(false);await p.locator('.window.front .live .entry:visible').fill('echo a$((1+1))b');await p.keyboard.press('Enter');await p.waitForFunction(()=>/^a2b$/m.test(document.querySelector('.window.front .term').innerText));
await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).node.querySelector('.close').click(),other);
// Opened again, a text that is edited is the window that it has.
const were=await ids();await p.evaluate(async()=>{const agent=tab.kernel.hand();try{await agent.act('open',{what:'one.txt'});}finally{agent.end();}});assert.deepEqual(await ids(),were);
// Where both stand, the text follows its file, and the editor stays where it is.
await p.evaluate(async()=>{const write=text=>tab.kernel.write('both.txt',new TextEncoder().encode(text));await write('first');await tab.desk.view('both.txt');await tab.edit('both.txt');tab.desk.front(tab.desk.windows().find(w=>w.main));await write('second');});
await p.waitForFunction(()=>[...document.querySelectorAll('.window pre.text')].some(one=>/second/.test(one.textContent)),null,{timeout:5000});assert(await p.evaluate(()=>tab.desk.windows()[0].main===true));
// The label of a window comes back with it.
await p.evaluate(async window=>{const agent=tab.kernel.hand();try{await agent.does('label',{window,label:'build'});}finally{agent.end();}},main);
const held=()=>p.evaluate(()=>tab.desk.windows().filter(w=>!w.agent||w.app).map(w=>`${w.id} ${w.app?w.file:w.page?.url??w.key.replace(/ \d+$/,'')}`).sort());
await p.evaluate(async()=>{for(const [name,text] of [['page.html','<title>Page</title>hi'],['apps/plain.tl','return {}']])await tab.kernel.write(name,new TextEncoder().encode(text));tab.desk.open('files');await tab.desk.view('page.html');await tab.desk.view('apps/plain.tl');tab.desk.front(tab.desk.windows().find(w=>w.main));});;const stood=await held();
await p.waitForTimeout(6500);await p.reload();await p.waitForFunction(()=>document.querySelector('.window.first h2')?.textContent==='Terminal (build)',null,{timeout:30000});
// So does its id, in the shell too, while a new window gets one that was not there.
await t.idle();await p.waitForFunction(count=>tab.desk.windows().length>=count,stood.length);assert.deepEqual(await held(),stood);assert.equal(await run('echo $WINDOWID'),main);{const before=await ids();await p.evaluate(()=>tab.edit("new.txt"));const now=await ids();assert.equal(now.filter(id=>!before.includes(id)).length,1);}
console.log('ok');await t.ctx.close();process.exit();})().catch(error=>{console.log(error);process.exit(1);});
