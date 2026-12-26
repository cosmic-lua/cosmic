// `−` and `+` beside what is selected. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/sizes'),{p}=t;
 const until=async(does,want)=>{let got;for(let i=0;i<100;i++){got=await does().catch(error=>error.message);if(got===want)return;await p.waitForTimeout(80);}assert.fail(`${JSON.stringify(got)} is not ${JSON.stringify(want)}`);};
 const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
 /** Selects `words` where the last of `within` has them first. */
 const select=(within,words)=>p.evaluate(([within,words])=>{const root=[...document.querySelectorAll(within)].at(-1),walk=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf(words);if(at>=0){getSelection().setBaseAndExtent(walk.currentNode,at,walk.currentNode,at+words.length);return;}}throw new Error(`no ${words}`);},[within,words]);
 const chosen=()=>p.evaluate(()=>{const field=document.activeElement;return field?.matches('.editor textarea')?field.value.slice(field.selectionStart,field.selectionEnd):getSelection().toString();}),named=()=>p.locator('#selected:not([hidden]) .size > span').innerText({timeout:300}),place=()=>p.evaluate(()=>{const {left,top}=document.querySelector('#selected').style;return left+top;});
 const press=async(id,name,words)=>{await p.click(`#${id}`);await until(named,name);if(words!==undefined)await until(chosen,words);};
 const CODE='local a = 1\n\nlocal function f()\n  local s = "the heron"\n\n  return s\nend\n';
 await file('a.tl',CODE);await file('b.md','# Birds\n\nThe heron waits. It is *very* still, e.g. here.\n\n- one\n- two\n');
 await p.evaluate(()=>tab.desk.view('a.tl'));await p.waitForSelector('.window.front pre.text');
 await select('.window.front pre.text','heron');await until(named,'Word');assert(await p.locator('#less').isDisabled(),'nothing is smaller');const stood=await place();
 await press('more','Text','"the heron"');await press('more','Line','  local s = "the heron"');await press('more','Block','local function f()\n  local s = "the heron"');await press('more','All',CODE.trim());assert(await p.locator('#more').isDisabled(),'nothing is larger');
 assert.equal(await place(),stood,'the buttons stay under the pointer');
 await press('less','Block');await press('less','Line');await press('less','Text');await press('less','Word','heron');
 // A size of the person's, which counts at once.
 await file('open.tl','require("cosmic.open").run({}, { { name = "Function", match = [[(?ms)^local function .*?^end$]] }, { name = "Block", match = "" } })\n');
 await until(()=>p.evaluate(async()=>(await tab.cosmic('sizes',{before:'local function f()\n',left:'',right:'  x = 1',after:'\nend',prose:false,cut:true})).more?.join()),'0,30');
 await select('.window.front pre.text','heron');await until(named,'Word');await press('more','Text');await press('more','Line');await press('more','Function',CODE.slice(13).trim());
 // What cannot be used is told, and the ones of before stay.
 await file('open.tl','require("cosmic.open").run({}, { { name = "Pair", match = "(a" } })\n');await t.type('open log');await until(()=>p.evaluate(()=>/open: size 1, Pair: /.test(tab.desk.windows().find(w=>w.key==='log')?.node.innerText??'')),true);
 await t.type('rm open.tl');await t.idle();
 // A page has sentences, across what is bold in it, and its blocks are apart.
 await p.evaluate(()=>tab.desk.view('b.md'));await p.waitForSelector('.window.front .page p');await select('.window.front .page','ver');await until(named,'Part');
 await press('more','Word','very');await press('more','Sentence','It is very still, e.g.');await press('more','Line','The heron waits. It is very still, e.g. here.');await press('more','All');assert.match(await chosen(),/^Birds\s[^]*two\s*$/);await press('less','Line');await press('less','Sentence');await press('less','Word','very');
 await select('.window.front .page','one');await until(named,'Word');await press('more','Block');assert.match(await chosen(),/^one\s+two$/);
 // What is typed in, and a terminal.
 await p.evaluate(()=>tab.desk.edit?.('a.tl'));await t.type('edit a.tl');await p.waitForSelector('.editor textarea');await p.waitForTimeout(500);
 await p.evaluate(()=>{const e=document.querySelector('.editor textarea'),at=e.value.indexOf('heron');e.focus();e.setSelectionRange(at,at+5);});await until(named,'Word');await press('more','Text','"the heron"');await press('less','Word','heron');
 await t.type("echo 'see a.tl:4:3 now'");await t.idle();await p.evaluate(()=>document.activeElement.blur());await select('.window.first .term > :not(.live)','4:3');await until(named,'Part');await press('more','Name','a.tl:4:3');await press('more','Command',"echo 'see a.tl:4:3 now'");
 // On a phone the row has the whole width, and each button is large.
 await p.setViewportSize({width:390,height:760});await p.waitForTimeout(300);await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.path==='b.md')));await select('.window.front .page','heron');await until(named,'Word');
 const row=await p.locator('#selected').boundingBox(),more=await p.locator('#more').boundingBox();assert(row.x===0&&row.width===390&&more.width>=44&&more.height>=44,JSON.stringify([row,more]));await press('more','Sentence','The heron waits.');
 console.log('ok');await t.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
