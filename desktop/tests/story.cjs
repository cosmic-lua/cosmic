// The first minutes as a newcomer has them, the sky that is a file, and what a bad sky.svg does.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/story';fs.rmSync(d,{recursive:true,force:true});
const t=await L.open(d,{viewport:{width:1280,height:800}});t.p.setDefaultTimeout(6000);await t.idle();
const said=async(line,part)=>{const was=(await t.text()).length;await t.type(line);await t.p.waitForFunction(([was,part])=>[...document.querySelectorAll('.term')].at(-1).innerText.slice(was).includes(part),[was,part],{timeout:6000}).catch(()=>{throw new Error(`${line}: no ${part}`)});await t.p.waitForTimeout(100);};
const lit=()=>t.p.evaluate(()=>document.querySelectorAll('img.heaven').length);
// The last picture goes while the next comes.
const one=()=>t.p.waitForFunction(()=>document.querySelectorAll('img.heaven').length===1);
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
await said('cosmic lost.tl','One word in it is wrong');await said('cosmic sql "SELECT hours, degrees FROM stars WHERE constellation IS NULL" stars.csv','It has no name');
assert(/degrees\s+11\.9\s+-49\.5\s+sql: 1 row/.test(await t.text()),'what is printed keeps its order');
// The caret waits where the name goes, and what is saved leads on.
await t.type('edit stars.csv');const table=t.p.locator('textarea').nth(1);await table.waitFor();await t.p.waitForFunction(()=>document.activeElement===document.querySelectorAll('textarea')[1]);
await t.p.keyboard.type('Ada');assert(/\nAda,,11.90/.test(await table.inputValue()));await t.p.keyboard.press('Control+s');await t.p.waitForFunction(()=>document.querySelector('.term').innerText.includes('It has a name now'));
// The windows go, the star comes near and to the middle, and they come back, all before the words.
await t.type('cosmic sky.tl');await t.p.waitForSelector('.gazing');await t.p.waitForTimeout(3300);
const seen=await t.p.evaluate(()=>{const m=new DOMMatrix(getComputedStyle([...document.querySelectorAll('.heaven')].at(-1)).transform),i=[...document.querySelectorAll('.heaven')].at(-1),k=Math.max(i.clientWidth/960,i.clientHeight/520),at=m.transformPoint({x:i.clientWidth/2+(484-480)*k,y:i.clientHeight/2+(474.7-260)*k});return[at.x/innerWidth,at.y/innerHeight,getComputedStyle(document.querySelector('.window')).opacity,document.querySelector('.term').innerText.includes('There you are')]});
assert(Math.abs(seen[0]-0.5)<0.03&&Math.abs(seen[1]-0.45)<0.03&&seen[2]==='0'&&seen[3]===false,seen.join(' '));
await t.p.waitForFunction(()=>document.querySelector('.term').innerText.includes('There you are, Ada.'),null,{timeout:9000});await t.p.waitForFunction(()=>getComputedStyle(document.querySelector('.window')).opacity==='1');
await said('cosmic notes.tl','leave me a word');
// A quote left open says so, and nothing of it counts as done.
const shows=words=>t.p.waitForFunction(words=>document.querySelector('.term').innerText.includes(words),words,{timeout:8000}).catch(async e=>{throw Error(words+' is not in '+(await t.p.evaluate(()=>document.querySelector('.term').innerText)).slice(-900));});
const tap=async words=>{await t.p.locator('.types',{hasText:words}).last().click();assert((await t.p.evaluate(()=>tab.front().input.value)).startsWith(words));await t.p.keyboard.press('Enter');};
for(const line of ['cat > here.txt <<EOF',"It's here",'EOF'])await t.type(line);await t.idle();assert(!/A quote in that line/.test(await t.p.evaluate(()=>document.querySelector('.term').innerText)));
await t.type("cosmic notes.tl It's Ada");await shows('A quote in that line is open');await t.type('ls');await t.p.waitForTimeout(700);
assert(!/It is written down/.test(await t.p.evaluate(()=>document.querySelector('.term').innerText)));await tap("'");await shows('It is written down in a database');
// What is offered can be tapped inside of a program too.
await t.type('cosmic notes.tl "Who are you?"');await t.idle();await tap('cosmic repl');await t.p.waitForTimeout(700);await tap('2.512 ^ (1.98 - 0.85)');await shows('2.83');await tap('exit()');await t.p.waitForFunction(()=>document.querySelector('.term').innerText.includes('Someone has answered you'));
await said('cat reply.txt','Ada. That is a better name');await shows('You wrote: "Who are you?" That is a question for a lamp');await said('hello','Hello.');await shows('Would Ada look good with a ring');
await t.run('edit sky.tl');const ring=t.p.locator('.window',{has:t.p.locator('[data-path="sky.tl"]')});await ring.locator('textarea').fill((await ring.locator('textarea').inputValue()).replace('boolean = false','boolean = true'));await ring.locator('button',{hasText:'Run'}).click();await shows('It suits Ada.');
// Where a window closes, the terminal in front has the keyboard.
await ring.locator('.close').click();assert(await t.p.evaluate(()=>document.querySelector('.term').contains(document.activeElement)));
await shows('Something near Ada blinks');
// The second part, to its end, by what is offered alone but for the letter and the names.
const editor=path=>t.p.locator('.window',{has:t.p.locator(`[data-path="${path}"]`)}),back=()=>t.p.waitForFunction(()=>!document.body.classList.contains('gazing')&&tab.front().idle,null,{timeout:9000});
await said('ls -a','.night-13');await said('cat .night-13','not in the notes');await tap('head signal.csv');await shows('Stars do not blink like that');await tap('cosmic sql "SELECT light, count(*)');await shows('somebody with a lamp');
await tap('cosmic signal.tl');await shows('I SEE YOUR LIG[....]T');await tap('edit signal.tl');
await editor('signal.tl').locator('textarea').fill((await editor('signal.tl').locator('textarea').inputValue()).replace('G = "--.",','G = "--.", H = "....",'));await editor('signal.tl').locator('button',{hasText:'Run'}).click();
await shows('I SEE YOUR LIGHT I AM WREN LOOK AT 10 HOURS MINUS 38');await shows('So that is who was here before you');
await tap("echo 'Wren,,10,-38,1.2'");await shows('They were next to you all the time');await back();
await tap('cosmic signal.tl "Hello Wren"');await t.p.waitForSelector('.gazing');await t.p.waitForTimeout(4000);await t.p.keyboard.press('Shift');await shows('Something blinks back');await tap('cosmic signal.tl answer.csv');await shows('SOMEONE WOULD COME');assert.equal(await t.p.evaluate(async()=>(new TextDecoder().decode(await tab.kernel.bytes('sky.svg')).match(/id="lamp"/g)??[]).length),1);
await tap('edit stars.csv');await back();const table2=editor('stars.csv').locator('textarea');await table2.fill((await table2.inputValue()).replace('Ada,,','Ada,The Lamp,').replace('Wren,,','Wren,The Lamp,'));await editor('stars.csv').locator('button',{hasText:'Save'}).click();
await shows('They are together now');await tap('cosmic sky.tl');await shows('The Lamp. It goes from one of you');await back();
await tap('cosmic postcard.tl');await shows('That was the last star of 20');await tap('open postcard.html');await t.p.waitForTimeout(1500);if(process.env.SHOT)await t.p.screenshot({path:process.env.SHOT});
// It is there after a reload, and nothing is said again.
await t.p.reload();await t.idle();await t.p.waitForSelector('img.heaven');await one();
// Nothing in the file runs or is asked for, and one that is damaged changes nothing.
const asked=[];t.p.on('request',q=>asked.push(q.url()));
await t.p.evaluate(()=>tab.kernel.write('sky.svg',new TextEncoder().encode('<svg xmlns="http://www.w3.org/2000/svg" width="96" height="52" onload="parent.pwned=1"><script>parent.pwned=1;fetch("http://localhost:8090/evil")</script><image href="http://localhost:8090/evil.png" width="9" height="9"/><foreignObject width="9" height="9"><iframe xmlns="http://www.w3.org/1999/xhtml" src="http://localhost:8090/evil"/></foreignObject><rect width="96" height="52" fill="navy"/></svg>')));
await t.p.waitForTimeout(1500);assert.equal(await t.p.evaluate(()=>self.pwned),undefined);assert(!asked.some(url=>/evil/.test(url)),asked.join(' '));await one();
await t.p.evaluate(()=>tab.kernel.write('sky.svg',new TextEncoder().encode('<svg')));await t.p.waitForTimeout(500);await one();
await t.run('rm sky.svg');await t.p.waitForFunction(()=>!document.querySelector('img.heaven'),null,{timeout:4000});
// A fresh start has files of its own, for as long as the browser's tab is there, and changes nothing of these.
await t.run('echo mine > mine.txt');const other=await t.ctx.newPage();other.setDefaultTimeout(6000);const ls=async()=>{await other.waitForFunction(()=>document.querySelector('.term')&&tab.front().idle);return other.evaluate(async()=>(await tab.cosmic('files')).files.map(file=>file.path).filter(path=>!path.startsWith('.')).sort().join(' '))};
await other.goto(new URL('/your-fresh-start',t.p.url()).href);assert.equal(await ls(),'lost.tl notes.tl sky.tl stars.csv');await other.evaluate(()=>tab.kernel.write('x.txt',new Uint8Array(1)));await other.reload();assert(/x\.txt/.test(await ls()),'a reload keeps it');
await other.close();const again=await t.ctx.newPage();await again.goto(new URL('/your-fresh-start',t.p.url()).href);await again.waitForFunction(()=>document.querySelector('.term')&&tab.front().idle);assert(!await again.evaluate(async()=>(await tab.cosmic('files')).files.some(file=>file.path==='x.txt')),'another tab begins anew');
assert(/mine/.test(await t.run('cat mine.txt; ls')));
console.log('PASS');await t.ctx.close()})().catch(e=>{console.log('FAIL',e.message);process.exit(1)});
