// The first minutes as a newcomer has them, the sky that is a file, and what a bad sky.svg does.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d='/tmp/w/d/story';fs.rmSync(d,{recursive:true,force:true});
const t=await L.open(d,{viewport:{width:1280,height:800}});t.p.setDefaultTimeout(6000);await t.idle();
const said=async(line,part)=>{const was=(await t.text()).length;await t.type(line);await t.p.waitForFunction(([was,part])=>[...document.querySelectorAll('.term')].at(-1).innerText.slice(was).includes(part),[was,part],{timeout:6000}).catch(()=>{throw new Error(`${line}: no ${part}`)});await t.p.waitForTimeout(100);};
const lit=()=>t.p.evaluate(()=>document.querySelectorAll('img.heaven').length);
assert.equal(await lit(),0,'it begins in the dark');
await said('ls','One of these makes light');
// The line is written at the prompt by a click, and entered by the visitor.
await t.p.locator('.types',{hasText:'cosmic sky.tl'}).last().click();assert.equal(await t.p.locator('.live input').inputValue(),'cosmic sky.tl');
await said('cosmic sky.tl','edit sky.tl');await t.p.waitForSelector('img.heaven');
await t.type('edit sky.tl');const text=t.p.locator('textarea').first();await text.waitFor();const was=await text.inputValue(),before=await t.p.locator('img.heaven').last().getAttribute('src');
const run=()=>t.p.getByRole('button',{name:'Run'}).dispatchEvent('click');
await text.fill(was.replace('local STARS','lcal STARS'));await run();await t.p.waitForFunction(()=>document.querySelector('.term').innerText.includes('The sky is as it was'));
assert.equal(await t.p.locator('img.heaven').last().getAttribute('src'),before);
await text.fill(was.replace('dodgerblue','orange'));await run();await t.p.waitForFunction(()=>document.querySelector('.term').innerText.includes('Nobody else has that sky'));
await said('cosmic lost.tl','It never began');await said('cosmic sql "SELECT hours, degrees FROM stars WHERE constellation IS NULL" stars.csv','It has no name');
assert(/degrees\s+11\.9\s+-49\.5\s+sql: 1 row/.test(await t.text()),'what is printed keeps its order');
await t.type('edit stars.csv');await t.p.locator('textarea').nth(1).waitFor();await said("sed -i 's/^,,/Ada,,/' stars.csv",'$');
await t.p.waitForFunction(()=>[...document.querySelectorAll('textarea')].at(-1).value.includes('\nAda,,'),null,{timeout:4000});
await said('cosmic sky.tl','There you are');
await t.type('cosmic lock');await t.p.waitForTimeout(500);const live=await t.p.evaluate(()=>tab.front().idle);if(!live)await t.p.keyboard.press('Control+c');
await t.p.waitForFunction(()=>document.querySelector('.term').innerText.includes('It talks back'),null,{timeout:6000});
// It is there after a reload, and nothing is said again.
await t.p.reload();await t.idle();await t.p.waitForSelector('img.heaven');assert.equal(await lit(),1);
// Nothing in the file runs or is asked for, and one that is damaged changes nothing.
const asked=[];t.p.on('request',q=>asked.push(q.url()));
await t.p.evaluate(()=>tab.kernel.write('sky.svg',new TextEncoder().encode('<svg xmlns="http://www.w3.org/2000/svg" width="96" height="52" onload="parent.pwned=1"><script>parent.pwned=1;fetch("http://localhost:8090/evil")</script><image href="http://localhost:8090/evil.png" width="9" height="9"/><foreignObject width="9" height="9"><iframe xmlns="http://www.w3.org/1999/xhtml" src="http://localhost:8090/evil"/></foreignObject><rect width="96" height="52" fill="navy"/></svg>')));
await t.p.waitForTimeout(1500);assert.equal(await t.p.evaluate(()=>self.pwned),undefined);assert(!asked.some(url=>/evil/.test(url)),asked.join(' '));assert.equal(await lit(),1);
await t.p.evaluate(()=>tab.kernel.write('sky.svg',new TextEncoder().encode('<svg')));await t.p.waitForTimeout(500);assert.equal(await lit(),1);
await t.run('rm sky.svg');await t.p.waitForFunction(()=>!document.querySelector('img.heaven'),null,{timeout:4000});
// A fresh start has files of its own, for as long as the browser's tab is there, and changes nothing of these.
await t.run('echo mine > mine.txt');const other=await t.ctx.newPage();other.setDefaultTimeout(6000);const ls=async()=>{await other.waitForFunction(()=>document.querySelector('.term')&&tab.front().idle);return other.evaluate(async()=>(await tab.cosmic('files')).files.map(file=>file.path).filter(path=>!path.startsWith('.')).sort().join(' '))};
await other.goto('http://localhost:8090/your-fresh-start');assert.equal(await ls(),'lost.tl notes.tl sky.tl stars.csv');await other.evaluate(()=>tab.kernel.write('x.txt',new Uint8Array(1)));await other.reload();assert(/x\.txt/.test(await ls()),'a reload keeps it');
await other.close();const again=await t.ctx.newPage();await again.goto('http://localhost:8090/your-fresh-start');await again.waitForFunction(()=>document.querySelector('.term')&&tab.front().idle);assert(!await again.evaluate(async()=>(await tab.cosmic('files')).files.some(file=>file.path==='x.txt')),'another tab begins anew');
assert(/mine/.test(await t.run('cat mine.txt; ls')));
console.log('PASS');await t.ctx.close()})().catch(e=>{console.log('FAIL',e.message);process.exit(1)});
