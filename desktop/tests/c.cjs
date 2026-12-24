// What a review found: Ctrl-D for a program, a page that stops the tab, a desk of another form, keys in the text.
const L=require('./lib.cjs'),fs=require('fs');(async()=>{const d='/tmp/w/d/c1';fs.rmSync(d,{recursive:true,force:true});let t=await L.open(d,{viewport:{width:1360,height:820}});await t.idle();const D=async()=>{await t.p.keyboard.press('Control+d');await t.p.waitForTimeout(700)};
await t.run('X=kept; mkdir w; cd w');await t.type('cat > note.txt');await t.p.waitForTimeout(300);await t.type('one line');await D();await t.run('cat note.txt; echo $X; pwd');
await t.type('cosmic repl');await t.p.waitForTimeout(800);await t.type('1 + 1');await t.p.waitForTimeout(300);await D();await t.run('echo $X still');
await t.run('cp note.txt b.txt; cp note.txt c.txt; edit c.txt');await t.p.waitForTimeout(300);console.log('editor',await t.p.locator('textarea').inputValue());
await t.run('export TOKEN=abcdef; echo sk-or-v1-abcdefabcdefabcdef');await t.p.waitForTimeout(2500);
const desk=()=>t.p.evaluate(()=>tab.cosmic('secret',{name:'desk'}));console.log('keys kept',/abcdef/.test((await desk()).value));
await t.p.evaluate(()=>tab.cosmic('secret',{name:'trying',value:'yes'}));await t.run('cd; cosmic sky.tl; open sky.svg');await t.p.waitForTimeout(2500);await t.p.evaluate(()=>tab.cosmic('secret',{name:'trying',value:'yes'}));await t.p.reload();await t.idle();await t.p.waitForTimeout(500);console.log('after a stop',await t.p.locator('.window h2').allInnerTexts());
for(const bad of ['{"all": 7}','nonsense','{"all":[{"key":"terminal 1","at":[1,2,3,4],"text":[null],"past":[]}]}']){await t.p.evaluate(b=>tab.cosmic('secret',{name:'desk',value:b}),bad);await t.p.reload();await t.idle();console.log('desk',bad.slice(0,14),await t.p.locator('.window h2').allInnerTexts())}
await t.type('');await D();console.log('exit at the prompt:',(await t.text()).slice(0,60));await t.ctx.close()})().catch(e=>{console.log(e);process.exit(1)})
