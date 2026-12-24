// The colors of the editor and of `cosmic repl`: the same text behind the field, in the same place, and a key in a long file.
const {open}=require('./lib.cjs');(async()=>{const t=await open('/tmp/w/prof-hl'),{p}=t;p.setDefaultTimeout(9000);await p.waitForSelector('.live input');await p.waitForTimeout(3000);
const long=Array.from({length:2000},(_,i)=>`local v${i} = f("text ${i}", ${i}) -- a note`).join('\n');
for(const [name,text] of [['uni.tl','-- é 漢字 😀\nlocal s = "😀é" .. x\nlocal long = "'+'wide word '.repeat(40)+'" -- end\n'],['marks.md','# A *b*\n\n>`a` >[a](b)\n- **c** `d``e`\n```sh\nls &>x\n```\n'],['plain.txt','local x = 1\n'],['long.tl',long]])await p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
const look=()=>p.evaluate(()=>{const e=[...document.querySelectorAll('.editor')].at(-1),t=e.querySelector('textarea'),c=e.querySelector('.colors');return {colored:t.className==='colored',same:[...c.children].map(d=>d.textContent==='\n'?'':d.textContent).join('\n')===t.value,spans:c.querySelectorAll('span').length,tall:t.scrollHeight===c.scrollHeight,at:t.scrollTop===c.scrollTop};});
const hold=(good,what)=>{if(!good)throw new Error(what);};
for(const name of ['uni.tl','marks.md','plain.txt','long.tl']){await t.run('edit '+name,5000);await p.waitForTimeout(1000);const got=await look();console.log(name,JSON.stringify(got));hold(got.tall&&got.at&&(name==='plain.txt'?!got.colored:got.colored&&got.same&&got.spans>0),name);}
console.log('a key, median and most, ms',await p.evaluate(async()=>{const t=[...document.querySelectorAll('.editor textarea')].at(-1),all=[];t.focus();t.setSelectionRange(t.value.length>>1,t.value.length>>1);for(const c of 'local value = "text" -- note'){const from=performance.now();document.execCommand('insertText',false,c);await new Promise(done=>requestAnimationFrame(()=>setTimeout(done)));all.push(performance.now()-from);await new Promise(done=>setTimeout(done,60));}all.sort((a,b)=>a-b);return [all[all.length>>1],all.at(-1)].map(Math.round).join(' ');}));
const after=await look();hold(after.same&&after.tall&&after.at,'the text after the keys');
await t.type('cosmic repl');await p.waitForTimeout(3000);await t.type('{ name = "é", n = 12 }');await p.waitForTimeout(800);
hold(await p.evaluate(()=>document.querySelectorAll('.term .c6, .term .c2').length)===2,'the values are in color');
await p.locator('.live input').last().fill('local MY_TOKEN = "hunter2 four"');await p.waitForTimeout(500);await p.keyboard.press('Enter');await p.waitForTimeout(500);await t.type('{ API_KEY = "hunter2" }');await p.waitForTimeout(500);
hold(await p.evaluate(()=>{const {text,past}=tab.front().kept();return !JSON.stringify([text,past]).match(/hunter2|four/);}),'a key is not kept');
await p.locator('.live input').last().fill('local a = ');await p.evaluate(()=>tab.front().name(['dropped.txt']));
hold(await p.evaluate(()=>{const f=[...document.querySelectorAll('.live input')].at(-1);return f.value==='local a = dropped.txt '&&f.parentNode.querySelector('.colors').textContent===f.value;}),'a name put in the line shows');
await p.keyboard.press('Control+c');await p.waitForTimeout(500);await p.keyboard.press('Control+d');await p.waitForTimeout(800);
hold(await p.evaluate(()=>![...document.querySelectorAll('.live input')].at(-1).classList.contains('colored')),'the shell is plain');
hold(/^false\s+true\s+false\s/m.test(await t.run('TERM=dumb cosmic -e \'print(require("cosmic.proc").color(1))\'; cosmic -e \'print(require("cosmic.proc").color(1))\'; cosmic -e \'print(require("cosmic.proc").color(1))\' | cat',9000)),'what is not drawn is plain');
console.log('good');await t.ctx.close();})().catch(error=>{console.log('ERR',error.message);process.exit(1);});
