// The row under a terminal on a phone: the lines entered last, and what a tapped name offers.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');
const UA='Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
(async()=>{const d=L.dir+'/taps';fs.rmSync(d,{recursive:true,force:true});
 const t=await L.open(d,{viewport:{width:402,height:812},deviceScaleFactor:2,hasTouch:true,isMobile:true,userAgent:UA}),{p}=t;await t.idle();await p.waitForTimeout(1500);
 // `idle` of lib.cjs puts the keys in the terminal, so a press waits by itself.
 const row=()=>p.locator('#words button').allInnerTexts(),press=async text=>{await p.locator('#words').getByRole('button',{name:text,exact:true}).tap();await p.waitForTimeout(200);await p.waitForSelector('#words:not(.waits)',{state:'attached'});};
 const rows=async(...want)=>{for(let i=0;i<50&&(await row()).join()!==want.join();i++)await p.waitForTimeout(100);assert.deepEqual(await row(),want);};
 const focus=()=>p.evaluate(()=>document.activeElement.tagName),away=()=>p.evaluate(()=>document.activeElement.blur()),line=p.locator('.front .live .entry');
 /** Taps the word `word` where the terminal shows it last. */
 const tap=async word=>{const at=await p.evaluate(word=>{let found;for(const walk=document.createTreeWalker(document.querySelector('.front .term'),4);walk.nextNode();){const {currentNode:node}=walk,i=node.data.lastIndexOf(word);if(i>=0){const range=document.createRange();range.setStart(node,i);range.setEnd(node,i+word.length);document.querySelector('.front .term').scrollTop+=range.getBoundingClientRect().y-300;const {x,y,width,height}=range.getBoundingClientRect();found=[x+width/2,y+height/2];}}return found;},word);assert(at,word);if(process.env.SHOTS)await p.screenshot({path:L.dir+'/tap-'+word+'.png'}),console.log(word,at);await p.touchscreen.tap(...at);};
 await rows('ls','hint');await away();await press('ls');assert.match(await t.text(),/stars\.csv/);assert.equal(await focus(),'BODY','no keyboard comes');
 // What the hint sets apart comes first, also where it floats in or `hint` gives it, and until it is entered. What a program prints so does not.
 await t.run('hint');await away();await rows('cosmic sky.tl','hint','ls');await t.run("printf '    \\033]8;;type:\\007echo never\\033]8;;\\007\\n'");await away();assert(!(await row()).includes('echo never'),(await row()).join());assert.equal((await row())[0],'cosmic sky.tl');
 await p.evaluate(()=>tab.front().say('\nWords.\n\n    \x1b]8;;type:\x07echo of a hint\x1b]8;;\x07\n','hint'));await p.waitForFunction(()=>document.querySelector('#words button').textContent==='echo of a hint');
 await press('echo of a hint');assert.match(await t.text(),/\nof a hint\n/);await p.waitForTimeout(300);assert.equal(await p.evaluate(()=>tab.front().advised),'','entered, it goes');await t.run('hint');await away();const next=await row();assert(next.indexOf('echo of a hint')>0&&(await t.text()).includes(`\n    ${next[0]}\n`),next.join());
 await p.waitForTimeout(1500);await p.reload();await t.idle();await away();await p.waitForFunction(line=>document.querySelector('#words button')?.textContent===line,next[0]);
 await p.evaluate(()=>{const one=tab.front();one.advised='';one.entered=[];});
 await t.run('echo one two');await away();await rows('echo one two','ls','hint');
 // A file.
 await tap('stars.csv');await rows('open stars.csv','edit stars.csv','cat stars.csv','stars.csv …');assert.equal(await focus(),'BODY');assert.equal(await p.evaluate(()=>[...CSS.highlights.get('tapped')].join()),'stars.csv');
 await p.screenshot({path:L.dir+'/taps-1.png'});
 // What is typed and not entered stays.
 await line.fill('draft');await away();await press('cat stars.csv');assert.match(await t.text(),/cat stars\.csv\n/);assert.equal(await line.inputValue(),'draft');await rows('cat stars.csv','echo one two','ls','hint');
 await line.fill('');await away();assert.equal(await p.evaluate(()=>CSS.highlights.has('tapped')),false);
 // A name at the prompt opens the keyboard; so does a word that is no name, and nothing else is offered then.
 await tap('lost.tl');await rows('cosmic lost.tl','edit lost.tl','cosmic check lost.tl','lost.tl …');await line.evaluate(node=>{node.value='wc -l';node.setSelectionRange(5,5);});
 await p.locator('#words').getByRole('button',{name:'Put lost.tl at the prompt'}).tap();assert.equal(await line.inputValue(),'wc -l lost.tl ');assert.equal(await focus(),'TEXTAREA');
 await line.fill('');await away();await tap('browser');assert.equal(await focus(),'TEXTAREA');await rows('cat stars.csv','echo one two','ls','hint');
 // A line that was entered, elsewhere than at home.
 await t.run('mkdir -p sub && echo x > sub/a.md && cd sub');await t.run('ls');await away();await tap('a.md');await rows('open a.md','edit a.md','cat a.md','a.md …');
 await tap('echo one two');await rows('echo one two');await press('echo one two');assert.match(await t.text(),/~\/sub \$ echo one two\none two\n/);
 // What a program prints is no line that was entered, and what one reads is none either.
 await t.run("printf '~/sub $ echo %s\\n' never");await away();const mark=await t.text();assert.match(mark,/\n~\/sub \$ echo never\n/);await tap('never');assert(!(await row()).some(text=>/echo never/.test(text)),(await row()).join());
 await t.type('read x');await p.waitForTimeout(500);await t.type('an answer');await t.idle();await away();assert(!(await row()).includes('an answer'),(await row()).join());assert((await row()).includes('read x'));
 // A long line is a button that shows all of it, and one with a gap is none.
 const long='echo '+'0123456789 '.repeat(9)+'end';await t.run(long);await t.run('echo a     b');await away();assert(!(await row()).some(text=>text.startsWith('echo a ')||text===long));
 await tap('echo 0123456789');await rows(long);const wide=await p.locator('#words button').boundingBox();assert(wide.x>=0&&wide.x+wide.width<=402&&wide.height>50,JSON.stringify(wide));await p.screenshot({path:L.dir+'/taps-long.png'});
 // Another terminal's line that ends changes nothing here.
 await p.evaluate(()=>document.querySelector('#desk').append(Object.assign(document.createElement('div'),{id:'other'})));await p.evaluate(()=>{const one=document.querySelector('#other');one.dispatchEvent(new Event('turn',{bubbles:true}));one.remove();});await rows(long);
 // A name with a long number is no key, and a line that ended in a space is the same line.
 await t.run('echo x > photo_20261225_143012.txt && ls');await away();await tap('photo_20261225_143012.txt');await rows('open photo_20261225_143012.txt','edit photo_20261225_143012.txt','cat photo_20261225_143012.txt','photo_20261225_143012.txt …');
 await t.run('echo spaced ');await away();await p.waitForTimeout(600);await tap('echo spaced');await rows('echo spaced');
 // A key in a line is no button, and a terminal of an agent has no row.
 await t.run('export API_KEY=sk-0123456789abcdef');assert(!(await row()).some(text=>/sk-/.test(text)),(await row()).join());
 // With a key, a name can be remarked on, with its whole line.
 await t.run("echo 'see stars.csv today'");await away();await p.waitForTimeout(300);await p.evaluate(()=>{tab.desk.windows().find(w=>w.key==="terminal 1").chat.on=true;});await tap('stars.csv');await p.locator('#words').getByRole('button',{name:'Comment',exact:true}).tap();await p.waitForSelector('#remark:not([hidden])');await p.locator('#remark button:text-is("Add")').tap();await p.waitForSelector('.ui-feed + .ui .ui-column');assert.equal(await p.locator('.ui-feed + .ui .ui-column').innerText(),'see stars.csv today');
 await p.evaluate(()=>{const main=tab.desk.windows().find(w=>w.key==="terminal 1");tab.desk.windows().find(w=>w.key==='chat').shut();main.chat.on=false;tab.desk.front(main);});
 // While a line runs, a press does nothing.
 await t.type('sleep 1');await p.waitForTimeout(200);assert(await p.locator('#words.waits').count());await p.locator('#words button').last().tap();await t.idle();assert.doesNotMatch((await t.text()).split('sleep 1').at(-1),/hint/);
 await t.type('open files');await p.waitForFunction(()=>document.querySelector('.front h2').textContent==='Files');assert.equal(await p.locator('#words').isVisible(),false);
 // A computer has none.
 await p.setViewportSize({width:1200,height:800});await p.waitForTimeout(200);assert.equal(await p.locator('#words').isVisible(),false);
 console.log('taps ok');await t.ctx.close();
})().catch(e=>{console.log(e);process.exit(1);});
