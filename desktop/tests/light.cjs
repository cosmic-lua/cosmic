// The light: the piece of the text in front that is lit, which a scroll and a press move. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert'),{dir}=require('./lib.cjs');
const CODE=Array.from({length:60},(_,i)=>`local function f${i}(a)\n  local s = "see src/a${i}.tl now"\n\n  return s .. a, ${i}\nend\n`).join('\n'),PAGE='# Birds\n\nThe heron waits. It is *very* still,\nand grey. See [the list](a.tl).\n\n- one\n- two\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```\nx = 1\ny = 2\n```\n\n'+'A heron stands in the water and waits. '.repeat(40)+'\n';
const CLICK=550;
/** What a test does with the page `p`: `press` is a click or a tap, alone. */
const hands=(p,press)=>{
 const until=async(does,want)=>{let got;for(let i=0;i<60;i++){got=await does().catch(error=>error.message);if(want instanceof RegExp?want.test(got):got===want)return;await new Promise(done=>setTimeout(done,80));}assert.fail(`${JSON.stringify(got)} is not ${want instanceof RegExp?want:JSON.stringify(want)}`);};
 const lit=()=>p.evaluate(()=>tab.lit()?.words??'');
 return {until,lit,is:want=>until(lit,want),
  file:(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]),
  /** Shows a file, and waits until something of it is lit. */
  view:async name=>{await p.evaluate(name=>tab.desk.view(name),name);await until(()=>p.evaluate(name=>tab.desk.windows().find(w=>w.node.matches('.front'))?.path===name&&!!tab.lit()+'',name),'true');},
  roll:by=>p.evaluate(by=>{const all=[...document.querySelectorAll('.window.front :is(.app, .term)')].find(node=>node.checkVisibility());all.scrollTop+=by;},by),
  /** The place of `words` in the window in front, `into` letters in. */
  place:(words,into=1)=>p.evaluate(([words,into])=>{const walk=document.createTreeWalker(document.querySelector('.window.front .body'),NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf(words);if(at<0||walk.currentNode.parentElement.closest('.live'))continue;const range=document.createRange();range.setStart(walk.currentNode,at+into);range.setEnd(walk.currentNode,at+into+1);const b=range.getBoundingClientRect();if(b.width)return[b.x+b.width/2,b.y+b.height/2];}throw new Error('no '+words);},[words,into]),
  press:async(at,want)=>{await press(at);if(want!==undefined)await until(lit,want);},
  row:()=>p.evaluate(()=>[...document.querySelectorAll('#selected:not([hidden]) > button:not([hidden])')].map(node=>node.textContent).join())};
};
const f=n=>`local function f${n}(a)\n  local s = "see src/a${n}.tl now"`;
(async()=>{
 const t=await start(dir+'/light'),{p}=t,h=hands(p,async at=>{await p.waitForTimeout(CLICK);await p.mouse.click(...at);}),{until,lit,is,file,view,roll,place,press,row}=h;
 await file('a.tl',CODE);await file('b.md',PAGE);await file('s.csv','name,far\nVega,25\nDeneb,2600\n');await file('src/a1.tl','local x = 1\n');
 // The first block at the top, the last one at the end, and each one between them on the way.
 await view('a.tl');await is(f(0));assert.equal(await row(),'');
 const met=new Set([await lit()]);for(let i=0;i<120;i++){await roll(15);await p.waitForTimeout(40);met.add(await lit());}
 const blocks=CODE.split(/\n\n/).map(one=>one.trimEnd());let last=-1;for(const one of met){const at=blocks.indexOf(one);assert(at>=0,one);last=Math.max(last,at);}
 assert(met.size===last+1&&last>20,`${met.size} of ${last+1}`);await roll(1e6);await is('  return s .. a, 59\nend');await roll(-1e6);await is(f(0));
 // A press jumps, and on what is lit it goes through the pieces, and begins anew.
 let at=await place('src/a1.tl',5);await press(at,f(1));await until(row,'Open,Comment');
 await press(at,'  local s = "see src/a1.tl now"');await press(at,'"see src/a1.tl now"');await press(at,'src/a1.tl');await press(at,'a1');await press(at,f(1));
 // It keeps its size elsewhere: a line, and a word, which a scroll makes a line.
 await press(at,'  local s = "see src/a1.tl now"');await press(await place('f3'),'local function f3(a)');await press(await place('f3'),'f3');await press(await place('f2'),'f2');
 await roll(30);await is(/^\s*(local|return|end)\b[^\n]*$/);await until(row,'');
 // After a press the light goes on from there.
 await roll(-1e6);await is('local function f0(a)');await press(await place('f0'),'f0');await press(await place('f0'),f(0));await press(await place('f3'),f(3));await roll(10);await is(/a3.tl|, 3\n/);
 // The name under the press opens.
 at=await place('src/a1.tl',5);await press(at);await until(row,/Open/);await p.click('#open');await until(()=>p.evaluate(()=>tab.desk.windows().find(w=>w.node.matches('.front')).path),/^src\/a/);
 // What is selected by hand counts first, and nothing is lit then.
 await view('b.md');await is('Birds');const from=await place('heron',0),to=await place('waits',4);await p.mouse.move(...from);await p.mouse.down();await p.mouse.move(...to,{steps:4});await p.mouse.up();await until(()=>p.evaluate(()=>getSelection().toString()+tab.lit()),/^heron wait.*null$/);
 await press(await place('heron'),'The heron waits. It is very still, and grey. See the list.');assert.equal(await p.evaluate(()=>getSelection().isCollapsed),true);
 // Prose has sentences, across what is bold. A page has items, rows of a table, code, and parts of a long paragraph.
 at=await place('very');await press(at,'It is very still, and grey.');await press(at,'very');await press(at,/^The heron.*list\.$/);
 for(const [words,want] of [['one','one'],['two','two'],['1','1\t2'],['x = 1','x = 1\ny = 2']])await press(await place(words,0),want);
 at=await place('A heron stands');await until(row,/Comment/);await p.screenshot({path:dir+'/light.png'});await press(at,/^(A heron stands in the water and waits\. ?){10,20}$/);
 // A text that is too short to scroll: the wheel moves the light.
 await view('s.csv');await is('name,far');await p.mouse.move(...await place('Vega'));for(const want of ['Vega,25','Deneb,2600']){for(let i=0;i<30&&await lit()!==want;i++){await p.mouse.wheel(0,4);await p.waitForTimeout(50);}await is(want);}for(let i=0;i<30&&await lit()!=='name,far';i++){await p.mouse.wheel(0,-8);await p.waitForTimeout(50);}await is('name,far');
 // The text changes: what is lit stays, or is found anew.
 await press(await place('Deneb'),'Deneb,2600');await file('s.csv','name,far\nVega,25\nDeneb,2600\nAltair,17\n');await until(()=>p.evaluate(()=>/Altair/.test(document.querySelector('.window.front .text').textContent)+''),'true');await is('Deneb,2600');
 // The blocks are the person's to choose.
 await file('open.tl','require("cosmic.open").run({}, { { name = "Block", match = [[(?ms)^local function .*?^end$]] } })\n');await view('a.tl');await roll(-1e6);await p.evaluate(()=>tab.cosmic('sizes',{before:'',left:'',right:'',after:'x'}));
 await until(async()=>{await press(await place('f1'));await p.waitForTimeout(250);return lit();},/^local function f1[^]*\nend$/);await p.evaluate(()=>tab.kernel.remove('open.tl'));
 // Comment is about what is lit, with its place.
 await until(async()=>{await press(await place('f1'));await p.waitForTimeout(250);return lit();},f(1));await until(row,/Comment/);await p.click('#comment');await until(()=>p.innerText('#remark p'),/^local function f1\(a\) local s/);await p.fill('#remark textarea','why?');await p.click('#remark .main');
 await p.waitForSelector('.front .message textarea');await until(()=>p.locator('.ui-feed + .ui .ui-column').first().innerText(),/local function f1/);
 // In a terminal nothing is lit at the end; further up it is, and a press there lights too, until the next key.
 await t.type('for i in 1 2 3 4 5 6 7 8 9; do echo "a line $i"; echo; done; seq 200 290');await t.idle();assert.equal(await lit(),'');await roll(-300);await is(/^2\d\d(\n2\d\d){1,7}$/);await roll(1e6);await is('');
 await press(await place('285'),/^2\d\d(\n2\d\d)*$/);await press(await place('285'),'285');await p.keyboard.type('x');await is('');await p.keyboard.press('Backspace');
 // New output, and then the first press lights again; Open looks in the folder of the line that printed the name.
 await press(await place('285'));await t.type('seq 300 390');await t.idle();await is('');await press(await place('385'),/^3\d\d(\n3\d\d)*$/);
 await file('deep/q.tl','x\n');await t.type('cd deep');await t.idle();await t.type('ls');await t.idle();await until(async()=>{await press(await place('q.tl'));await p.waitForTimeout(250);return lit();},/^~\/deep \$ ls\nq\.tl$/);await until(row,/Open/);await t.type('cd ..');await t.idle();
 // So it is in a chat, where a message is no part of the one before.
 await t.type('open chat');await p.waitForSelector('.front .message textarea');t.play.reply='The sky is blue. The sea is green.\n\n- a boat\n- a bird';await p.fill('.front .message textarea','what is there');await p.keyboard.press('Enter');await p.waitForFunction(()=>/a bird/.test(document.querySelector('.front .told').innerText)&&document.querySelector('.front > header > .stop').hidden,null,{timeout:20000});await p.waitForTimeout(500);
 assert.equal(await lit(),'');at=await place('sea is');await press(at,'The sky is blue. The sea is green.');await press(at,'The sea is green.');await press(await place('what is there'),'what is there');
 // The person's words are a quote, which has a blue line already: the light has none there, and goes up to that one.
 for(let i=0;i<4&&!await p.locator('.front .light.block').count();i++)await press(await place('what is there'),'what is there');
 assert.deepEqual(await p.evaluate(()=>{const one=document.querySelector('.front .light > i'),quote=[...document.querySelectorAll('.front .told blockquote')].find(node=>/what is there/.test(node.textContent)&&!node.querySelector('blockquote'));return [getComputedStyle(one).borderLeftWidth,Math.round(one.getBoundingClientRect().left-quote.getBoundingClientRect().left),getComputedStyle(quote).borderLeftWidth];}),['0px',3,'3px']);
 await press(await place('a boat'),'a boat');
 // A character of two units is not cut: a press below such a text, and one long line of them.
 await file('e.md','One.\n\n'+'😀'.repeat(30)+'\n');await view('e.md');const low=await place('😀',0);for(let i=0;i<8;i++){await p.mouse.click(low[0]+i*43,low[1]+300);await p.waitForTimeout(90);}
 await file('e.txt','a'+'😀'.repeat(20000));await view('e.txt');await view('s.csv');await press(await place('Vega'),'Vega,25');
 // A text that scrolls a little: after a press, the scroll alone reaches the first line and the last.
 await file('k.txt',Array.from({length:22},(_,i)=>`row ${i}`).join('\n\n'));await view('k.txt');await press(await place('row 9'),'row 9');await roll(20);await p.waitForTimeout(100);await roll(-1e4);await is('row 0');await roll(1e4);await is('row 21');await roll(-1e4);await is('row 0');
 // A new line before what was pressed: that press is over.
 await press(await place('row 3'),'row 3');await until(row,/Comment/);await file('k.txt','new\n\n'+Array.from({length:22},(_,i)=>`row ${i}`).join('\n\n'));await until(row,'');
 // What the page hides is no part of the text, wide code does not make the page wider, and a drag and a double click select.
 await file('w.md','# Wide\n\n```\n'+'word '.repeat(200)+'\n```\n\nThe end.\n');await view('w.md');await press(await place('word'),/^word word/);assert.equal(await p.evaluate(()=>{const all=document.querySelector('.window.front .app');return all.scrollWidth-all.clientWidth;}),0);
 await file('h.md',Array.from({length:60},(_,i)=>`Part ${i}.`).join('\n\n')+'\n\nThe end.\n');await p.evaluate(()=>tab.desk.view('h.md'));await p.waitForFunction(()=>document.querySelector('.window.front .page')?.children.length===61);
 await p.evaluate(()=>{const all=document.querySelectorAll('.window.front .page p');for(let i=20;i<45;i++)all[i].style.display='none';});await is('Part 0.');
 for(let i=0;i<50;i++){await roll(30);await p.waitForTimeout(40);assert(await p.evaluate(()=>{const one=tab.lit().range.getBoundingClientRect(),{top,bottom}=document.querySelector('.window.front .app').getBoundingClientRect();return one.height>0&&one.top>top-4&&one.bottom<bottom+4;}),await lit());}await is('The end.');
 const e=await place('end');await p.waitForTimeout(CLICK);await p.mouse.dblclick(...e);await p.waitForTimeout(400);assert.match(await p.evaluate(()=>getSelection().toString()),/^end/);assert.equal(await lit(),'');
 await press(e,'The end.');const x=await place('end',0);await p.waitForTimeout(CLICK);await p.mouse.move(x[0]-4,x[1]);await p.mouse.down();await p.mouse.move(x[0]+4,x[1],{steps:3});await p.mouse.up();await p.waitForTimeout(400);assert.equal(await p.evaluate(()=>getSelection().toString()),'e');
 await t.ctx.close();
 // A finger, where each of two quick taps counts, a link still opens, and the microphone takes what is lit.
 const phone=await start(dir+'/light-touch',{viewport:{width:402,height:812},hasTouch:true,isMobile:true,userAgent:'Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148'}),q=phone.p,g=hands(q,async at=>{await q.waitForTimeout(200);await q.touchscreen.tap(...at);});
 await phone.ctx.addInitScript({content:'self.SpeechRecognition=class{start(){}stop(){}abort(){}};'});await q.reload();await phone.idle();
 await g.file('b.md',PAGE);await g.file('a.tl',CODE);await g.view('b.md');await g.is('Birds');at=await g.place('very');
 await g.press(at,/^The heron/);await q.touchscreen.tap(...at);await q.touchscreen.tap(...at);await g.is('very');await g.press(at,/^The heron/);await g.press(at,/^It is/);
 await q.locator('#speak').tap();await g.until(()=>q.innerText('#said .about span'),'It is very still, and grey.');await q.locator('#said').getByRole('button',{name:'Cancel'}).tap();
 await q.waitForTimeout(300);await q.touchscreen.tap(...await g.place('the list'));await g.until(()=>q.evaluate(()=>/a\.tl/.test(document.querySelector('.window.front > header').textContent)+''),'true');
 // A tap takes the focus from a field.
 await g.view('b.md');await q.evaluate(()=>{const field=document.createElement('input');document.querySelector('.window.front').append(field);field.focus();});await g.press(await g.place('very'),/very/);assert.equal(await q.evaluate(()=>document.activeElement.matches('input')),false);await q.evaluate(()=>document.querySelector('.window.front > input').remove());
 // In a terminal a tap is for the keyboard at the end, and lights further up.
 await q.evaluate(()=>{tab.open('terminal');});await phone.type('seq 200 290');await phone.idle();await q.evaluate(()=>document.activeElement.blur());await g.press(await g.place('288'));await q.waitForTimeout(300);assert.equal(await g.lit(),'');
 await q.evaluate(()=>document.activeElement.blur());await g.roll(-500);await g.is(/^2\d\d/);await q.waitForTimeout(200);const seen=(await g.lit()).split('\n')[0];await g.press(await g.place(seen),seen);assert.equal(await q.evaluate(()=>!!document.activeElement.closest('.live')),false);
 console.log('light ok');await phone.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
