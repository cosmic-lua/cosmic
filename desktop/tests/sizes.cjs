// A press on what is selected selects more. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/sizes'),{p}=t;
 const until=async(does,want)=>{let got;for(let i=0;i<60;i++){got=await does().catch(error=>error.message);if(want instanceof RegExp?want.test(got):got===want)return;await new Promise(done=>setTimeout(done,80));}assert.fail(`${JSON.stringify(got)} is not ${want instanceof RegExp?want:JSON.stringify(want)}`);};
 const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
 const chosen=()=>p.evaluate(()=>{const field=document.activeElement;return field?.matches('.editor textarea')?field.value.slice(field.selectionStart,field.selectionEnd):getSelection().toString();});
 /** The place of `words`, `into` letters in, where the last of `within` has them first. */
 const place=(within,words,into=1)=>p.evaluate(([within,words,into])=>{const root=[...document.querySelectorAll(within)].at(-1),walk=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf(words);if(at<0)continue;const range=document.createRange();range.setStart(walk.currentNode,at+into);range.setEnd(walk.currentNode,at+into+1);const b=range.getBoundingClientRect();return[b.x+b.width/2,b.y+b.height/2];}throw new Error(`no ${words}`);},[within,words,into]);
 /** A press by itself, so that no two make a double click. */
 const press=async(at,want)=>{await p.waitForTimeout(550);await p.mouse.click(...at);if(want!==undefined)await until(chosen,want);};
 const CODE='local a = 1\n\nlocal function f()\n  local s = "the heron"\n\n  return s\nend\n',pre='.window.front pre.text',page='.window.front .page';
 await file('a.tl',CODE);await file('b.md','# Birds\n\nThe heron waits. It is *very* still, e.g. here. See [the list](a.tl).\n\n- one\n- two\n');
 await p.evaluate(()=>tab.desk.view('a.tl'));await p.waitForSelector(pre);let at=await place(pre,'heron');
 await press(at,'');await p.waitForTimeout(550);await p.mouse.dblclick(...at);await until(chosen,'heron');
 await press(at,'"the heron"');await press(at,'  local s = "the heron"');await press(at,'local function f()\n  local s = "the heron"');await press(at,'heron');
 // Elsewhere in what is selected it is the word there, and beside it nothing.
 await press(at,'"the heron"');await press(await place(pre,'the'),'the');await press(await place(pre,'return'),'');
 // A size of the person's counts at once.
 await file('open.tl','require("cosmic.open").run({}, { { name = "Function", match = [[(?ms)^local function .*?^end$]] }, { name = "Block", match = "" }, { name = "Text", match = "" } })\n');
 await until(()=>p.evaluate(async()=>(await tab.cosmic('sizes',{before:'local function f()\n',left:'',right:'  x = 1',after:'\nend',prose:false})).piece?.join()),'0,30');
 await p.waitForTimeout(550);await p.mouse.dblclick(...at);await until(chosen,'heron');await press(at,'  local s = "the heron"');await press(at,CODE.slice(13).trim());await press(at,'heron');
 // What cannot be used is told, and the ones of before stay.
 await file('open.tl','require("cosmic.open").run({}, { { name = "Pair", match = "(a" } })\n');await t.type('open log');await until(()=>p.evaluate(()=>/open: size 1, Pair: /.test(tab.desk.windows().find(w=>w.key==='log')?.node.innerText??'')+''),'true');
 await t.type('rm open.tl');await t.idle();
 // A page has sentences, across what is bold in it.
 await p.evaluate(()=>tab.desk.view('b.md'));await p.waitForSelector(page+' p');at=await place(page,'very');await p.mouse.dblclick(...at);await until(chosen,/^very ?$/);
 await press(at,'It is very still, e.g.');await press(at,'The heron waits. It is very still, e.g. here. See the list.');await press(at,'very');
 // What is typed in, where the caret says the place.
 await t.type('edit a.tl');await p.waitForSelector('.editor textarea');await p.waitForTimeout(500);
 const box=await p.locator('.editor textarea').boundingBox(),line=await p.evaluate(()=>{const s=getComputedStyle(document.querySelector('.editor textarea')),pen=document.createElement('canvas').getContext('2d');pen.font=s.font;return{high:parseFloat(s.lineHeight),wide:pen.measureText('m').width,top:parseFloat(s.paddingTop),left:parseFloat(s.paddingLeft)};});
 at=[box.x+line.left+line.wide*19.5,box.y+line.top+line.high*3.5];await p.mouse.dblclick(...at);await until(chosen,'heron');await press(at,'"the heron"');await press(at,'  local s = "the heron"');await press([at[0]-line.wide*12,at[1]],'local');
 await press([at[0],at[1]+line.high*2],'');
 // What is typed before an answer stays, and a double click is the browser's.
 await press(at);await p.waitForTimeout(550);await p.mouse.dblclick(...at);await until(chosen,'heron');
 await p.evaluate(()=>addEventListener('click',()=>setTimeout(()=>document.execCommand('insertText',false,'X')),{once:true}));
 await press(at);await p.waitForTimeout(700);assert.equal(await chosen(),'');await p.keyboard.type('Y');assert.match(await p.evaluate(()=>document.querySelector('.editor textarea').value),/"the \w*XY\w*"/);
 // A terminal: the line that was entered, and a name that it printed.
 await t.type("echo 'see a.tl:4:3 now'");await t.idle();at=await place('.window.first .term > :not(.live)','a.tl:4:3',5);await p.waitForTimeout(550);await p.mouse.dblclick(...at);await until(chosen,/^\w/);await press(at,'a.tl:4:3');await press(at,"echo 'see a.tl:4:3 now'");
 await t.ctx.close();
 // A finger: the first tap selects the word, the second of two quick ones counts too, and a link still opens.
 const f=await start(require('./lib.cjs').dir+'/sizes-touch',{viewport:{width:402,height:812},hasTouch:true,isMobile:true}),q=f.p;
 const picked=()=>q.evaluate(()=>getSelection().toString()),tap=async(at,want)=>{await q.touchscreen.tap(...at);await until(picked,want);};
 await q.evaluate(text=>tab.kernel.write('b.md',new TextEncoder().encode(text)),'The heron waits. It is "very still" here, e.g. at [the list](a.tl).\n\nNext.\n');
 await q.evaluate(()=>tab.kernel.write('a.tl',new TextEncoder().encode('local a = 1\n')));await q.evaluate(()=>tab.desk.view('b.md'));await q.waitForSelector(page+' p');await q.waitForTimeout(800);
 const spot=words=>q.evaluate(([page,words])=>{const walk=document.createTreeWalker(document.querySelector(page),NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf(words);if(at<0)continue;const range=document.createRange();range.setStart(walk.currentNode,at+1);range.setEnd(walk.currentNode,at+2);const b=range.getBoundingClientRect();return[b.x+b.width/2,b.y+b.height/2];}},[page,words]);
 at=await spot('still');await tap(at,'still');await tap(at,'"very still"');await tap(at,'It is "very still" here, e.g.');await tap(at,/^The heron waits.*list\.$/);await tap(at,'still');
 await tap(at,'"very still"');await tap(await spot('heron'),'heron');await tap(await spot('Next'),'Next');
 await q.waitForTimeout(400);await tap(at,'still');await q.touchscreen.tap(...at);await q.touchscreen.tap(...at);await until(picked,'It is "very still" here, e.g.');
 // The keyboard goes, as iOS shows no selection beside a field that has the focus.
 await q.evaluate(()=>{const field=document.createElement('input');document.querySelector('.window.front').append(field);field.focus();});await tap(await spot('heron'),'heron');assert.equal(await q.evaluate(()=>document.activeElement.matches('input')),false);
 await q.evaluate(()=>document.querySelector('.window.front > input').remove());await q.waitForTimeout(400);await q.touchscreen.tap(...await spot('list'));await until(()=>q.evaluate(()=>document.querySelector('.window.front pre.text, .window.front .editor textarea')?1:0),1);
 // A field that is no editor is the browser's: a tap gives it the focus.
 await q.evaluate(()=>{const say=document.createElement('textarea');say.className='probe';say.value='some words';document.querySelector('.window.front').prepend(say);});await q.touchscreen.tap(...await q.evaluate(()=>{const b=document.querySelector('.probe').getBoundingClientRect();return[b.x+20,b.y+10];}));await until(()=>q.evaluate(()=>document.activeElement.className),'probe');await q.evaluate(()=>document.querySelector('.probe').remove());
 // A field: the word by a long press, here set, and more by a tap in it.
 await q.evaluate(()=>tab.kernel.write('c.tl',new TextEncoder().encode('local s = "the heron"\n')));await q.evaluate(()=>tab.edit('c.tl'));await q.waitForSelector('.window.front .editor textarea');await q.waitForTimeout(500);
 const typed=()=>q.evaluate(()=>{const field=document.querySelector('.window.front .editor textarea');return field.value.slice(field.selectionStart,field.selectionEnd);});
 const mid=await q.evaluate(()=>{const field=document.querySelector('.window.front .editor textarea'),s=getComputedStyle(field),pen=document.createElement('canvas').getContext('2d'),b=field.getBoundingClientRect();pen.font=s.font;field.focus();field.setSelectionRange(15,20);return[b.x+parseFloat(s.paddingLeft)+17.5*pen.measureText('m').width,b.y+parseFloat(s.paddingTop)+parseFloat(s.lineHeight)/2];});
 await q.touchscreen.tap(...mid);await until(typed,'"the heron"');
 console.log('ok');await f.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
