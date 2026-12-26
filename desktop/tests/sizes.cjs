// In a field, a press on what is selected selects more. Needs `node desktop/serve.mjs`. On text that is only read a press moves the light: light.cjs.
const {start}=require('./agent.cjs'),assert=require('assert');
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/sizes'),{p}=t;
 const until=async(does,want)=>{let got;for(let i=0;i<60;i++){got=await does().catch(error=>error.message);if(want instanceof RegExp?want.test(got):got===want)return;await new Promise(done=>setTimeout(done,80));}assert.fail(`${JSON.stringify(got)} is not ${want instanceof RegExp?want:JSON.stringify(want)}`);};
 const file=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
 const chosen=()=>p.evaluate(()=>{const field=document.activeElement;return field?.matches('.editor textarea')?field.value.slice(field.selectionStart,field.selectionEnd):getSelection().toString();});
 /** A press by itself, so that no two make a double click. */
 const press=async(at,want)=>{await p.waitForTimeout(550);await p.mouse.click(...at);if(want!==undefined)await until(chosen,want);};
 const CODE='local a = 1\n\nlocal function f()\n  local s = "the heron"\n\n  return s\nend\n';
 await file('a.tl',CODE);let at;
 // A size of the person's counts at once.
 await file('open.tl','require("cosmic.open").run({}, { { name = "Function", match = [[(?ms)^local function .*?^end$]] }, { name = "Block", match = "" }, { name = "Text", match = "" } })\n');
 await until(()=>p.evaluate(async()=>(await tab.cosmic('sizes',{before:'local function f()\n',left:'',right:'  x = 1',after:'\nend',prose:false})).piece?.join()),'0,30');
 // What cannot be used is told, and the ones of before stay.
 await file('open.tl','require("cosmic.open").run({}, { { name = "Pair", match = "(a" } })\n');await t.type('open log');await until(()=>p.evaluate(()=>/open: size 1, Pair: /.test(tab.desk.windows().find(w=>w.key==='log')?.node.innerText??'')+''),'true');
 await t.type('rm open.tl');await t.idle();
 // What is typed in, where the caret says the place.
 await t.type('edit a.tl');await p.waitForSelector('.editor textarea');await p.waitForTimeout(500);
 const box=await p.locator('.editor textarea').boundingBox(),line=await p.evaluate(()=>{const s=getComputedStyle(document.querySelector('.editor textarea')),pen=document.createElement('canvas').getContext('2d');pen.font=s.font;return{high:parseFloat(s.lineHeight),wide:pen.measureText('m').width,top:parseFloat(s.paddingTop),left:parseFloat(s.paddingLeft)};});
 at=[box.x+line.left+line.wide*19.5,box.y+line.top+line.high*3.5];await p.mouse.dblclick(...at);await until(chosen,'heron');await press(at,'"the heron"');await press(at,'  local s = "the heron"');await press([at[0]-line.wide*12,at[1]],'local');
 await press([at[0],at[1]+line.high*2],'');
 // What is typed before an answer stays, and a double click is the browser's.
 await press(at);await p.waitForTimeout(550);await p.mouse.dblclick(...at);await until(chosen,'heron');
 await p.evaluate(()=>addEventListener('click',()=>setTimeout(()=>document.execCommand('insertText',false,'X')),{once:true}));
 await press(at);await p.waitForTimeout(700);assert.equal(await chosen(),'');await p.keyboard.type('Y');assert.match(await p.evaluate(()=>document.querySelector('.editor textarea').value),/"the \w*XY\w*"/);
 await t.ctx.close();
 const f=await start(require('./lib.cjs').dir+'/sizes-touch',{viewport:{width:402,height:812},hasTouch:true,isMobile:true}),q=f.p;
 // A finger: the word by a long press, here set, and more by a tap in it.
 await q.evaluate(()=>tab.kernel.write('c.tl',new TextEncoder().encode('local s = "the heron"\n')));await q.evaluate(()=>tab.edit('c.tl'));await q.waitForSelector('.window.front .editor textarea');await q.waitForTimeout(500);
 const typed=()=>q.evaluate(()=>{const field=document.querySelector('.window.front .editor textarea');return field.value.slice(field.selectionStart,field.selectionEnd);});
 const mid=await q.evaluate(()=>{const field=document.querySelector('.window.front .editor textarea'),s=getComputedStyle(field),pen=document.createElement('canvas').getContext('2d'),b=field.getBoundingClientRect();pen.font=s.font;field.focus();field.setSelectionRange(15,20);return[b.x+parseFloat(s.paddingLeft)+17.5*pen.measureText('m').width,b.y+parseFloat(s.paddingTop)+parseFloat(s.lineHeight)/2];});
 await q.touchscreen.tap(...mid);await until(typed,'"the heron"');
 console.log('ok');await f.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
