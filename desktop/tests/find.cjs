// Find in the window in front: in a terminal, also what is out of sight and in more than one color; in an editor; in a drawn page and one of a file; and what the keys do.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/find';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();await p.waitForTimeout(1500);
const bar=p.locator('.find input'),count=p.locator('.find .count');
/** What is shown as found: the words, and whether they are in sight in `root`. */
const shown=()=>p.evaluate(()=>{const [mark]=CSS.highlights.get('found-now')??[];if(!mark)return null;const range=document.createRange();range.setStart(mark.startContainer,mark.startOffset);range.setEnd(mark.endContainer,mark.endOffset);const at=range.getBoundingClientRect(),in_=mark.startContainer.parentElement.closest('.body').getBoundingClientRect();return [range.toString(),at.top>=in_.top&&at.bottom<=in_.bottom];});
const finds=async(text,says,words)=>{await bar.fill(text);await p.waitForFunction(([node,says])=>document.querySelector(node)?.textContent===says,['.find .count',says],{timeout:5000}).catch(async()=>{throw new Error(`${text}: want ${says}, got ${await count.textContent()}`);});await p.waitForTimeout(150);if(words)assert.deepEqual(await shown(),[words,true],text);};
// `tab.front()` takes the keys, so it is asked for once.
await p.evaluate(()=>(self.T=tab.front()).print(Array.from({length:9000},(_,i)=>`\x1b[34mfile-${i}\x1b[0m some words of a line that is long\n`).join('')));
await p.keyboard.press('Control+f');
await finds('FILE-4123 some','1 of 1','file-4123 some');await finds('no such words','None');await finds('file-812','2 of 11','file-812');
await p.keyboard.press('Enter');await p.waitForTimeout(150);assert.equal(await count.textContent(),'3 of 11');assert.deepEqual(await shown(),['file-812',true]);
await p.keyboard.press('Shift+Enter');for(let i=0;i<2;i++)await p.keyboard.press('Control+Shift+g');await p.waitForTimeout(150);assert.equal(await count.textContent(),'11 of 11','it goes round');
// What comes is found too, and moves nothing.
const place=()=>p.evaluate(()=>{const [mark]=CSS.highlights.get('found-now'),range=document.createRange();range.setStart(mark.startContainer,0);return range.getBoundingClientRect().top;}),was=await place();await p.evaluate(()=>{const {down}=T;T.down=()=>{};T.print('file-8129 once more\n');T.down=down;});await p.waitForFunction(()=>document.querySelector('.find .count').textContent==='11 of 12');assert(Math.abs(await place()-was)<2,'new text scrolls');
await p.keyboard.press('Escape');assert.deepEqual(await p.evaluate(()=>[document.querySelectorAll('.find').length,CSS.highlights.size,document.activeElement===T.input]),[0,0,true]);
// An editor: with colors and without, and what was found is chosen in its text.
await p.evaluate(async()=>{const e=new TextEncoder();await tab.kernel.write('x.tl',e.encode('local é = 1\n'.repeat(300)+'\nlocal other = 2\n'));await tab.kernel.write('y.txt',e.encode('one two\nthree two\n'));await tab.kernel.write('z.html',e.encode('<h1>Hi there</h1><p>one\n two <b>three</b></p><p hidden>three</p><script>/* three */</script><div style="height:3000px"></div><p>three end'));});
for(const [file,text,says] of [['x.tl','local other','1 of 1'],['y.txt','TWO','1 of 2']]){await t.type('edit '+file);const field=p.locator(`.editor textarea[data-path="${file}"]`);await field.waitFor();await p.waitForTimeout(600);await field.click();await p.keyboard.press('Control+f');await finds(text,says,text.toLowerCase());await p.keyboard.press('Escape');
 assert.deepEqual(await field.evaluate(one=>[one===document.activeElement,one.value.slice(one.selectionStart,one.selectionEnd),one.classList.contains('colored')]),[true,text.toLowerCase(),file==='x.tl'],file);await p.locator('.window.front .close').click();}
// A page in a frame, which has another origin, looks by itself.
await t.type('open z.html');await p.waitForSelector('iframe');await p.waitForTimeout(1500);await p.locator('.window:has(iframe) h2').click();await p.locator('.window.front .seek').click();
await finds('three','1 of 2');await p.keyboard.press('Enter');await p.waitForFunction(()=>document.querySelector('.find .count').textContent==='2 of 2');await finds('one two three','1 of 1');await p.keyboard.press('Escape');
const box=await p.locator('iframe').boundingBox();await p.mouse.click(box.x+200,box.y+120);await p.keyboard.press('Control+f');await bar.waitFor({timeout:3000});
await p.locator('.window.front .close').click();assert.equal(await p.locator('.find').count(),0,'the bar goes with its window');
// A page learns no words but those that are typed for it, and takes no keys by the bar; the caret of an editor stays where the person put it.
await p.evaluate(()=>tab.kernel.write('spy.html',new TextEncoder().encode('<p>needle</p><script>const {exec}=RegExp.prototype,all=[];const {matchAll}=String.prototype;String.prototype.matchAll=function(what){all.push(what.source);document.title=all.join();return matchAll.call(this,what);}</script>')));
const spied=async()=>p.frames().at(-1).evaluate(()=>document.title);
await p.locator('.window.first h2').click();await p.keyboard.press('Control+f');await bar.fill('private words');await p.keyboard.press('Escape');
await t.type('open spy.html');await p.waitForSelector('iframe');await p.waitForTimeout(1500);await p.locator('.window:has(iframe) .seek').click();await p.waitForTimeout(300);assert.equal(await bar.inputValue(),'');assert.equal(await spied(),'');
await finds('needle','1 of 1');assert.equal(await spied(),'needle');await p.getByRole('button',{name:'Load again'}).click();await p.waitForTimeout(1500);assert.equal(await spied(),'','another page is told nothing');
await bar.press('Enter');await p.waitForFunction(()=>document.querySelector('.find .count').textContent==='1 of 1');await p.keyboard.press('Escape');await p.locator('.window.front .close').click();
await t.type('edit y.txt');const text=p.locator('.editor textarea').last();await text.waitFor();await p.waitForTimeout(600);await text.click();await p.keyboard.press('Control+f');await finds('two','1 of 2');await text.click();await p.keyboard.press('Control+End');await p.keyboard.type('more');await p.locator('.find button').last().click();await p.keyboard.type('!');
assert.equal(await text.inputValue(),'one two\nthree two\nmore!');
// The search over all: windows and files, each of which opens at the match.
await p.evaluate(()=>tab.kernel.write('deep/notes.md',new TextEncoder().encode('# Plan\n'+'words\n'.repeat(200)+'the needle is here\nand another Needle\n')));await p.evaluate(()=>tab.kernel.write('needle.bin',new Uint8Array([0,1,2])));
await p.evaluate(()=>T.print('a needle in the terminal\n'+'more\n'.repeat(400)));
await p.locator('.window.first h2').click();await p.keyboard.press('Control+Shift+f');const search=p.locator('.window',{has:p.locator('h2',{hasText:/^Search$/})}),field=search.locator('.ui-field input');await field.waitFor({timeout:20000});await p.waitForTimeout(500);
assert(await field.evaluate(one=>one===document.activeElement),'the search has the keys');const began=Date.now();await p.keyboard.type('needle',{delay:40});
const result=name=>search.locator('.ui-column .ui-column',{hasText:name});await result('needle.bin').waitFor({timeout:10000});console.log(`found after ${Date.now()-began-240} ms`);
const all=await search.locator('.body').innerText();assert(/Terminal\s+window\s+Open\s+(~ \$ )?a needle in the terminal/.test(all)&&/deep\/notes\.md\s+file\s+Open\s+the needle is here\s+and another Needle/.test(all),all);
await result('notes.md').getByRole('button').click();await p.waitForFunction(()=>document.querySelector('.find .count')?.textContent==='1 of 2');await p.waitForTimeout(300);assert.deepEqual(await shown(),['needle',true]);assert.equal(await p.locator('.window.front h2').textContent(),'deep/notes.md');
await p.keyboard.press('Control+Shift+f');await result('terminal').getByRole('button').click();await p.waitForFunction(()=>/ of /.test(document.querySelector('.window.front.first .find .count')?.textContent));await p.waitForTimeout(300);assert.deepEqual(await shown(),['needle',true]);
// From the bar, with what is looked for in it.
await bar.fill('another');await p.getByRole('button',{name:'Everywhere'}).click();await p.waitForFunction(()=>[...document.querySelectorAll('.ui-field input')].some(one=>one.value==='another'));await result('notes.md').first().waitFor();
// Letters of any script, and any space. An app has no words looked for in a page before the person enters them.
await p.evaluate(()=>tab.kernel.write('fr.txt',new TextEncoder().encode('une ÉCOLE   ici\n')));await p.keyboard.press('Control+Shift+f');await field.fill('école ici');await result('fr.txt').waitFor();
await t.type('open spy.html');await p.waitForSelector('iframe');await p.waitForTimeout(1500);await p.keyboard.press('Control+Shift+f');await field.fill('needle');await result('tab:/spy.html').getByRole('button').click();await p.waitForFunction(()=>document.querySelector('.find .count')?.textContent==='Enter finds it');assert.equal(await spied(),'');
// Neither Ctrl-G, a letter, nor an Enter that was held down since the press in the app enters them.
await p.keyboard.press('Control+g');await p.keyboard.press('End');await p.keyboard.type('x');await p.keyboard.press('Backspace');await p.keyboard.down('Shift');await p.keyboard.up('Shift');
await bar.evaluate(one=>one.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',repeat:true,bubbles:true,cancelable:true})));await p.waitForTimeout(300);assert.equal(await spied(),'');
await bar.press('Enter');await p.waitForFunction(()=>document.querySelector('.find .count').textContent==='1 of 1');
// Words of any length do not end the search, and what the desktop's own search reads is no act of an agent's.
await p.keyboard.press('Control+Shift+f');await field.fill('long '.repeat(4000));await p.waitForTimeout(500);await field.fill('école ici');await result('fr.txt').waitFor();
// The caret stays where the person went on in the text, also after Ctrl-G there.
await t.type('edit two.txt');const two=p.locator('.editor textarea[data-path="two.txt"]');await two.waitFor();await two.fill('one two\nthree two\n');await p.keyboard.press('Control+f');await finds('two','1 of 2');await two.click();await p.keyboard.press('Control+g');await p.keyboard.press('Control+End');await p.keyboard.type('more');
await p.locator('.find').getByRole('button',{name:'Close'}).click();await p.keyboard.type('!');assert.equal(await two.inputValue(),'one two\nthree two\nmore!');
await t.ctx.close();})().catch(error=>{console.log(error);process.exit(1);});
