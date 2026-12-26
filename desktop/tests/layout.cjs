// The setting `layout` of the desktop: in columns the windows share the room, and free they stay where they are.
const L=require('./lib.cjs'),assert=require('assert');(async()=>{
const t=await L.open(L.dir+'/layout',{viewport:{width:1360,height:860}}),{p}=t,wait=ms=>p.waitForTimeout(ms);
const write=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
/** The windows of each column, by what their keys end in, from the left and from the top, each with whether it is open. */
const shown=()=>p.evaluate(()=>{const all=tab.desk.windows().map(w=>({name:w.key.split(/[ /]/).at(-1),x:w.node.offsetLeft,y:w.node.offsetTop,tall:w.node.offsetHeight}));return [...new Set(all.map(({x})=>x))].sort((a,b)=>a-b).map(x=>all.filter(one=>one.x===x).sort((a,b)=>a.y-b.y).map(({name,tall})=>tall>36?name:`(${name})`).join(' ')).join(' | ');});
const until=async want=>{for(let i=0;i<60&&await shown()!==want;i++)await wait(100);assert.equal(await shown(),want);};
const box=()=>p.evaluate(()=>tab.desk.windows().map(w=>[w.key,w.node.offsetLeft,w.node.offsetTop,w.node.offsetWidth,w.node.offsetHeight]).sort());
await write('a.txt','a\n');await write('b.txt','b\n');await p.evaluate(()=>tab.desk.view('a.txt'));await wait(500);const free=await box();
await write('.config/cosmic/settings','desktop: layout columns\n');
await p.waitForFunction(()=>document.querySelector('#desk.columns')&&tab.desk.windows().every(w=>w.node.offsetHeight>800));const two=await shown();assert.match(two,/^(1 \| a\.txt|a\.txt \| 1)$/);
assert(await p.evaluate(()=>{const all=tab.desk.windows().map(w=>w.node.getBoundingClientRect());return all.every(one=>one.height>800&&one.width>600);}),JSON.stringify(await box()));
// A new one goes to a column, and those that stand there make room. It is there again after a reload.
await p.evaluate(()=>tab.desk.view('b.txt'));for(let i=0;i<60&&!/b\.txt/.test(await shown());i++)await wait(100);await wait(400);const three=await shown();assert.equal(three.split(/ \| | /).length,3);
await wait(2500);await p.reload();await t.idle();await until(three);
// It goes where the person lets go of it, and the column that it leaves takes another.
const drag=async(name,x,y)=>{const at=await p.locator('.window',{has:p.locator(`h2:text-is("${name}")`)}).locator('header h2').boundingBox();await p.mouse.move(at.x+20,at.y+at.height/2);await p.mouse.down();await p.mouse.move(x,y,{steps:4});await p.mouse.up();await wait(300);};
await drag('a.txt',200,10);await drag('b.txt',200,850);const pair=await shown();for(const name of ['a.txt','b.txt','a.txt']){await p.evaluate(name=>tab.desk.front(tab.desk.windows().find(w=>w.path===name)),name);await wait(300);assert.equal(await shown(),pair);}
// What the desktop makes of a move is told as that of who moved, once, and what others make room for as the layout's.
const placed=async act=>{const from=await p.evaluate(()=>tab.desk.events.count);await act();await wait(600);return p.evaluate(from=>tab.desk.events.all.get('placed').filter(({n})=>n>from).map(({window,by})=>[tab.desk.windows().find(w=>w.id===window).key.split(/[ /]/).at(-1),by]).sort(),from);};
{const by=await placed(()=>drag('b.txt',1000,850));assert.deepEqual(by.filter(([name])=>name==='b.txt'),[['b.txt','person']],JSON.stringify(by));assert(by.length>1&&by.every(([name,who])=>name==='b.txt'||who==='layout'),JSON.stringify(by));}
assert.match(await shown(),/b\.txt$/,await shown());await drag('b.txt',300,5);assert.match(await shown(),/^b\.txt/,await shown());
// An agent that places one has it stand in a column too, and one that closes leaves its room.
await p.evaluate(()=>tab.desk.windows().find(w=>w.path==='b.txt').shut());for(let i=0;i<60&&!/^\S+ \| \S+$/.test(await shown());i++)await wait(100);await wait(300);const left=await shown();assert.match(left,/^\S+ \| \S+$/);
// A press on the one or the other leaves each in its column.
for(const last of [0,1,0]){await p.evaluate(i=>tab.desk.front(tab.desk.windows().sort((a,b)=>a.key<b.key?-1:1)[i]),last);await wait(300);assert.equal(await shown(),left);}
// What is pressed stays below the pointer: in a full column a press on the title line of a small window opens it once it is over.
await p.setViewportSize({width:800,height:300});for(let i=0;i<60&&!/\(/.test(await shown());i++)await wait(100);const small=await p.evaluate(()=>{const w=tab.desk.windows().find(w=>w.node.offsetHeight===36);return {id:w.id,key:w.key,y:w.node.offsetTop};});
const title=await p.evaluateHandle(id=>tab.desk.windows().find(w=>w.id===id).node.querySelector('h2'),small.id),spot=await title.asElement().boundingBox();await p.mouse.move(spot.x+10,spot.y+9);await p.mouse.down();await wait(400);assert.equal(await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).node.offsetHeight,small.id),36);
await p.mouse.up();await p.waitForFunction(id=>tab.desk.windows().find(w=>w.id===id).node.offsetHeight>36,small.id);
// The columns come back with the room.
await p.setViewportSize({width:1360,height:860});await until(left);
// Free again, they stay as they are.
const was=await box();await write('.config/cosmic/settings','desktop: layout free\n');await p.waitForFunction(()=>!document.querySelector('#desk.columns'));await wait(300);assert.deepEqual(await box(),was);assert.equal(free.length,2);
await write('.config/cosmic/settings','desktop: layout rows\n');await p.waitForFunction(()=>tab.desk.log().some(line=>/layout is one of free, columns/.test(JSON.stringify(line))));
// A phone shows one at a time in any layout.
await write('.config/cosmic/settings','desktop: layout columns\n');await p.setViewportSize({width:390,height:780});await wait(500);assert(await p.evaluate(()=>tab.desk.windows()[0].node.offsetWidth===390));
await t.ctx.close();console.log('ok');})().catch(e=>{console.log('FAIL',e);process.exit(1);});
