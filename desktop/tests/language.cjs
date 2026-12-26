// The language server in the editor: what a build would refuse is shown as the person types, in place and in a list.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/language';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();
let name;const last=()=>p.locator(`.editor textarea[data-path="${name}"]`),list=()=>p.evaluate(()=>[...document.querySelectorAll('.problems')].at(-1).innerText);
const says=async(what,ms=30000)=>{await p.waitForFunction(what=>{const text=[...document.querySelectorAll('.problems')].at(-1)?.innerText??'';return what===''?text==='':text.includes(what);},what,{timeout:ms}).catch(async()=>{throw new Error(`not told: ${what}: ${await list()}`)});};
const wavy=()=>p.evaluate(()=>[...CSS.highlights.get('wrong')].map(String).filter(one=>one));
// A script needs no build.
await t.run('edit '+(name='one.tl'),5000);await last().waitFor();const began=Date.now();await last().fill('local n: integer = "a"\nprint(n)\n');await says('`"a"` is `string`');console.log('the first problem after',Date.now()-began,'ms');
assert.deepEqual(await wavy(),['"a"']);
let at=Date.now();await last().fill('local n: integer = 1\nprint(n)\n');await says('');console.log('gone after',Date.now()-at,'ms');assert.deepEqual(await wavy(),[]);
await last().fill('-- é\nlocal n = \nprint("é", m)\n');await says('2');
// A press on a problem leads to its place.
await last().fill('-- 1\n-- 2\nprint(absent)\n');await says('`absent` is not');await p.locator('.problems button').last().click();
assert.equal(await last().evaluate(e=>e.value.slice(e.selectionStart,e.selectionStart+6)),'absent');
// The names that fit, and the help of one: in the list, and under the pointer.
const names=()=>p.evaluate(()=>[...document.querySelectorAll('.names button')].map(one=>one.textContent));
await last().fill('local Fs = require("cosmic.fs")\nlocal got = ');await says('2');await last().press('Control+End');await last().pressSequentially('Fs.',{delay:30});at=Date.now();
await p.waitForSelector('.names button');console.log('the names after',Date.now()-at,'ms');assert.ok((await names()).includes('read'));
await last().pressSequentially('rea',{delay:30});assert.deepEqual(await names(),['read','readlink']);await p.waitForFunction(()=>/Reads the whole/.test(document.querySelector('.about').innerText));await p.screenshot({path:L.dir+'/language.png'});
await last().press('ArrowDown');await last().press('Enter');assert.match(await last().inputValue(),/= Fs\.readlink$/);await last().press('Control+z');assert.match(await last().inputValue(),/= Fs\.rea$/);
await last().press('End');await last().press('Backspace');await p.waitForSelector('.names',{state:'detached'});await last().press('Enter');assert.match(await last().inputValue(),/= Fs\.re\n$/);
await p.evaluate(()=>{const line=document.querySelector('.editor .colors > div'),all=new Range();all.selectNodeContents(line);window.place=all.getBoundingClientRect().toJSON();});const box=await p.evaluate(()=>window.place);
await p.mouse.move(box.x+60,box.y+8);at=Date.now();await p.waitForFunction(()=>/Files and directories/.test(document.querySelector('.about')?.innerText??''));console.log('the help after',Date.now()-at,'ms');await p.screenshot({path:L.dir+'/help.png'});
await last().press('Escape');await p.waitForSelector('.hints',{state:'detached'});
// A module's name is of several words, and a word that is gone asks for nothing.
await last().fill('');await last().pressSequentially('local Fs = require("cosmic.f',{delay:30});await p.waitForFunction(()=>[...document.querySelectorAll('.names button')].some(one=>one.textContent==='cosmic.fs'));
while((await p.locator('.names [aria-current]').innerText())!=='cosmic.fs')await last().press('ArrowDown');await last().press('Tab');assert.equal(await last().inputValue(),'local Fs = require("cosmic.fs');
await last().fill('');await last().press('p');await p.waitForSelector('.names button');await last().press('Backspace');await p.waitForSelector('.hints',{state:'detached'});
// Another program mends the file.
await last().fill('print(absent)\n');await last().press('Control+s');await says('`absent` is not');await t.run("printf 'print(1)\\n' > one.tl",5000);await says('');assert.equal(await last().inputValue(),'print(1)\n');
// In a project the modules are those of its files, as they are written.
await t.run('mkdir -p app/lib; cd app; printf \'local record shapes\\n  sides: integer\\nend\\nshapes.sides = 3\\nreturn shapes\\n\' > lib/shapes.tl; cosmic build >/dev/null; cd ..; edit '+(name='app/main.tl'),60000);await last().waitFor();
await last().fill('local shapes = require("lib.shapes")\nlocal s: string = shapes.sides\nprint(s)\n');await says('`shapes.sides` is `integer`');
await t.run('printf \'local record shapes\\n  sides: string\\nend\\nshapes.sides = "3"\\nreturn shapes\\n\' > app/lib/shapes.tl',5000);await says('');
assert.equal(await p.evaluate(()=>[...tab.kernel.live].filter(one=>one.words[0]==='lsp').length),2,'one server for each project');
console.log('ok');await t.ctx.close();})().catch(e=>{console.error(e.message);process.exit(1)});
