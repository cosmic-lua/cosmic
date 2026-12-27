// What is selected or lit in a window is a file of it, which a command of its tag reads, and an event says when it is another.
const L=require('./lib.cjs'),assert=require('assert');(async()=>{
 const t=await L.open(L.dir+'/selection',{viewport:{width:1300,height:800}}),{p}=t,wait=ms=>p.waitForTimeout(ms);await t.idle();
 const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),out=async line=>(await t.run(line)).split('\n').slice(1).join('\n').replace(/~ \$ ?$/,'').trim();
 const until=async(does,want)=>{let got;for(let i=0;i<60;i++){got=await does();if(got===want)return;await wait(100);}assert.fail(`${JSON.stringify(got)} is not ${JSON.stringify(want)}`);};
 await file('.config/cosmic/settings','*.md: tag wc -w $selection; cat $selection\n');await file('a.md','# Title\n\nOne two three.\n\nThe second part has more words.\n');
 await p.evaluate(()=>tab.desk.view('a.md'));const view=p.locator('.window:has(.page)');await view.locator('.tags button').nth(1).waitFor();
 const id=await p.evaluate(()=>{const w=tab.desk.windows().find(w=>w.path==='a.md');tab.desk.front(w);return w.id;}),now=()=>p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).selected??'',id);
 await t.run(`echo place 0 0 45% 90% > /dev/windows/$WINDOWID/ctl; echo place 50% 0 50% 70% > /dev/windows/${id}/ctl`);await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),id);
 assert.match(await view.locator('.tags').innerText(),new RegExp(`wc -w /dev/windows/${id}/selection`));
 // What a press lights is there, and stays while the terminal is in front.
 await wait(700);await view.getByText('One two three.').click();await until(now,'One two three.');assert.equal(await out(`cat /dev/windows/${id}/selection`),'One two three.');
 // A selection has its place, and a press on a button of the row reads it, though it is gone from the page then.
 await p.evaluate(id=>tab.desk.front(tab.desk.windows().find(w=>w.id===id)),id);await wait(300);await view.getByText('The second part has').dblclick({position:{x:45,y:8}});await wait(400);const word=await p.evaluate(()=>String(getSelection()).trim());assert(word&&!word.includes(' '),word);await until(async()=>(await now()).trim(),word);
 await wait(500);await view.locator('.tags button').nth(1).click();await wait(600);await t.idle();assert.match(await t.text(),new RegExp(`cat /dev/windows/${id}/selection\\s+${word}\\s`));
 // It is only read, and one with nothing is empty.
 assert.match(await out(`echo x > /dev/windows/${id}/selection`),/only read/);
 // The event tells which window.
 await t.type(`grep -m1 '"selection"' /dev/events`);await wait(800);await view.getByText('One two three.').click();await wait(300);await t.idle();assert.match(await t.text(),new RegExp(`\\{"what":"selection","window":"${id}"\\}`));
 await t.ctx.close();console.log('ok');process.exit();
})().catch(error=>{console.log(error);process.exit(1);});
