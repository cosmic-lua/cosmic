// A click with Ctrl or Cmd on a name opens what it names, and `open` and `edit` take a line of a file.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');
(async()=>{const d=L.dir+'/meant';fs.rmSync(d,{recursive:true,force:true});
 const t=await L.open(d,{viewport:{width:1500,height:900}}),{p}=t;await t.idle();
 const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
 await file('long.tl',Array.from({length:200},(_,i)=>`local a${i+1} = ${i+1}`).join('\n')+'\n');await file('my notes.md','one\ntwo\n');await file('sub/here.txt','see long.tl:3 and other.txt\n');await file('sub/other.txt','x\n');await file('other.txt','y\n');
 const area=name=>p.locator(`textarea[data-path="${name}"]`),picked=name=>area(name).evaluate(node=>node.value.slice(node.selectionStart,node.selectionEnd)),until=async(does,want)=>{let got;for(let i=0;i<60;i++){got=await does().catch(error=>error.message);if(got===want)return;await p.waitForTimeout(100);}assert.equal(got,want);};
 const keys=()=>p.evaluate(()=>[...document.querySelectorAll('.window h2')].map(one=>one.textContent)),close=()=>p.evaluate(()=>{for(const w of tab.desk.windows())if(w.key!=="terminal 1")w.node.querySelector('.close').click();});
 /** Clicks the last `word` that `within` shows. */
 const click=async(within,word,modifiers=['Control'])=>{await p.evaluate(within=>{const at=document.querySelector(within);tab.desk.front(tab.desk.windows().find(w=>w.node.contains(at)));},within);const at=await p.evaluate(([within,word])=>{let found;for(const walk=document.createTreeWalker(document.querySelector(within),4);walk.nextNode();){const {currentNode:node}=walk,i=node.data.lastIndexOf(word);if(i>=0){const range=document.createRange();range.setStart(node,i);range.setEnd(node,i+word.length);const box=range.getBoundingClientRect();found={x:box.x+box.width/2,y:box.y+box.height/2};}}return found;},[within,word]);assert(at,word);for(const key of modifiers)await p.keyboard.down(key);await p.mouse.click(at.x,at.y);for(const key of modifiers)await p.keyboard.up(key);};
 // A line of a file, by the shell.
 await t.run("printf 'é\\303\\251 = 1\\n' > wide.txt && edit wide.txt:1:5");await until(()=>area('wide.txt').evaluate(node=>node.selectionStart),2);await close();
 await t.run('edit long.tl:42:7');await until(()=>area('long.tl').evaluate(node=>[node.selectionStart,node.selectionEnd].join()),await area('long.tl').evaluate(node=>{const at=node.value.split('\n').slice(0,41).join('\n').length+1+6;return [at,at].join();}));
 assert(await area('long.tl').evaluate(node=>node.scrollTop>0),'the line is in sight');
 await t.run('open long.tl:150');await until(()=>picked('long.tl'),'local a150 = 150');await close();
 // By a click on what a program printed, there and nowhere without the key.
 await t.run("echo 'long.tl:7:local a7 = 7'");await click('.term','long.tl:7',[]);await p.waitForTimeout(300);assert(!(await keys()).includes('long.tl'));
 await click('.term','long.tl:7');await until(()=>picked('long.tl'),'local a7 = 7');await close();
 // A name with a space, which a sentence has.
 await t.run("echo 'I wrote it in my notes.md.'");await click('.term','notes.md');await until(async()=>(await keys()).includes('my notes.md'),true);await close();
 // Read where the line ran, also once the prompt stands elsewhere.
 await t.run('cd sub');await t.run('ls');await t.run('cd ..');await click('.term','other.txt');await until(async()=>(await keys()).includes('sub/other.txt'),true);await close();
 await t.run("mkdir -p 'my dir' && echo z > 'my dir/other.txt' && cd 'my dir'");await t.run('ls');await t.run('cd ..');await click('.term','other.txt');await until(async()=>(await keys()).includes('my dir/other.txt'),true);await close();
 // In a window: the folder of its file comes first, and then the home directory.
 await t.run('open sub/here.txt');await until(async()=>(await keys()).includes('sub/here.txt'),true);await p.waitForSelector('pre.text');await click('pre.text','other.txt');await until(async()=>(await keys()).includes('sub/other.txt'),true);
 await click('pre.text','long.tl:3');await until(()=>picked('long.tl'),'local a3 = 3');await close();
 // In an editor.
 await t.run('edit sub/here.txt');await area('sub/here.txt').focus();const box=await area('sub/here.txt').boundingBox();await p.keyboard.down('Control');await p.mouse.click(box.x+70,box.y+14);await p.keyboard.up('Control');await until(()=>picked('long.tl'),'local a3 = 3');await close();
 // A site asks first; what is not there opens nothing.
 await t.run('echo https://a.example/x and lost.txt');await click('.term','a.example');await p.waitForSelector('#ask .no');assert.match(await p.locator('#ask').innerText(),/https:\/\/a\.example\/x/);await p.click('#ask .no');
 const before=await keys();await click('.term','lost.txt');await p.waitForTimeout(500);assert.deepEqual(await keys(),before);
 // `edit` makes a new file where it stands, though the home directory has one of that name.
 await t.run('mkdir -p new && cd new && edit other.txt');await until(()=>area('new/other.txt').count(),1);await close();
 // An agent opens a line too.
 const row=await p.evaluate(async()=>{const agent=tab.kernel.hand();try{return await agent.act('open',{what:'long.tl:9'});}finally{agent.end();}});assert.equal(row.file,'long.tl');await until(()=>picked('long.tl'),'local a9 = 9');
 // Not where the person types: the next letter stays where it was going, saved or not.
 await area('long.tl').evaluate(node=>{node.focus();node.setSelectionRange(0,0);});await p.evaluate(async()=>{const agent=tab.kernel.hand();try{await agent.act('open',{what:'long.tl:12'});}finally{agent.end();}});await p.keyboard.type('x');assert((await area('long.tl').inputValue()).startsWith('xlocal a1 = 1\n'));await p.keyboard.press('Backspace');
 await area('long.tl').evaluate(node=>{node.focus();node.setSelectionRange(0,0);});await p.keyboard.type('-');await p.evaluate(async()=>{const agent=tab.kernel.hand();try{await agent.act('open',{what:'long.tl:12'});}finally{agent.end();}});await p.keyboard.type('- x\n');assert((await area('long.tl').inputValue()).startsWith('-- x\nlocal a1 = 1\n'));
 assert.match(await t.run('open sub'),/sub is a folder/);
 console.log('meant ok');await t.ctx.close();
})().catch(e=>{console.log(e);process.exit(1);});
