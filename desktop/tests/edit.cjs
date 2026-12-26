// What shows a file and what edits one, apps of the desktop's own (desktop/apps/view.tl, edit.tl). Needs `node desktop/serve.mjs`.
const fs=require('fs'),{start}=require('./agent.cjs');
(async()=>{
  const phone=!!process.env.PHONE,t=await start(process.env.PROF||require('./lib.cjs').dir+'/edit'+(phone?'-phone':''),phone?{viewport:{width:402,height:812},isMobile:true,hasTouch:true}:{}),{p,ctx}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const wait=ms=>p.waitForTimeout(ms),until=async(does,want,ms=20000)=>{let got;for(const end=Date.now()+ms;Date.now()<end;await wait(20)){got=await does();if(want(got))return got;}return got;};
  const put=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
  const window=name=>p.locator('.window',{has:p.locator('h2',{hasText:name})}),shows=(w,want)=>until(()=>w.locator('.body').textContent().catch(()=>''),x=>want.test(x));
  // A file is shown by an app as well, two at once, and as it is now. A link leads to the file beside it.
  await put('d/a b.md','# One\n\n[to the other](c%20d.txt)\n');await put('d/c d.txt','first');await p.evaluate(()=>tab.desk.view('d/a b.md'));const md=window(/^d\/a b\.md$/),txt=window(/^d\/c d\.txt$/);
  await shows(md,/to the other/);await md.locator('.link').click();ok('a link opens the file beside it',/first/.test(await shows(txt,/first/)));
  await put('d/c d.txt','second');ok('a file that changes is shown anew',/second/.test(await shows(txt,/second/)));await put('d/a b.md','# Two');ok('and Markdown too',/Two/.test(await shows(md,/Two/)));
  await put('long.txt','x'.repeat(3<<20));await p.evaluate(()=>tab.desk.view('long.txt'));const cut=await shows(window(/^long\.txt$/),/The rest is not shown: the file has 3145728 bytes/);ok('a long file is cut, and says so',/The rest/.test(cut),cut.slice(-200));
  // The editor is one as well. What is typed holds its window, is there after a reload, and stays while its own program is changed.
  const text=()=>p.locator('textarea[data-path="e.txt"]'),its=()=>p.evaluate(()=>{const w=tab.desk.windows().find(w=>w.key==='edit e.txt');return w?{unsaved:w.unsaved===true,title:w.heading()}:null;}),e=window(/^e\.txt/),file=()=>p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('e.txt')));
  await put('e.txt','one');await p.evaluate(()=>tab.edit('e.txt'));await text().waitFor();await put('e.txt','two');ok('a change of the file shows in its editor',await until(()=>text().inputValue(),x=>x==='two')==='two');
  await text().fill('mine');await put('e.txt','three');await wait(1000);ok('but not over what is typed',await text().inputValue()==='mine'&&(await its()).unsaved);
  await e.locator('.close').click();ok('it is not closed unasked',/is not saved/.test((await its())?.title),await its());
  await p.evaluate(()=>tab.leave_open());await p.reload();await text().waitFor({timeout:30000});ok('it is there after a reload',await until(()=>text().inputValue(),x=>x==='mine')==='mine'&&(await its()).unsaved&&await file()==='three',await its());
  const source=fs.readFileSync(require('path').join(__dirname,'../apps/edit.tl'),'utf8');await put('apps/edit.tl',source.replaceAll('"Save"','"Keep"'));await e.getByRole('button',{name:'Keep'}).waitFor();ok('and in a changed editor',await text().inputValue()==='mine'&&(await its()).unsaved);
  // One that moves the editor has the text all the same, and one that has none, or does not run, does not take the window.
  const app=async(from,to)=>put('apps/edit.tl',source.replace(from,to));
  await app('      Ui.row(tools),','      Ui.text("Above."), Ui.row(tools), Ui.text("Moved."),');await shows(e,/Moved/);ok('and where that moves it',await until(()=>text().inputValue(),x=>x==='mine')==='mine'&&(await its()).unsaved);
  await app('      Ui.editor(path,','      Ui.nothing(path,');await shows(e,/does not work/);ok('a broken one does not take its place',await text().inputValue()==='mine');
  await app('if path == "" then','if path ~= "" then');const none=await shows(e,/no editor for the text/);ok('nor one with no editor',/no editor for the text/.test(none)&&await text().inputValue()==='mine',none);
  // An app that ends gives the text to the next one.
  await app('  text, saved = now, false','  if now == "end" then error("over") end\n  text, saved = now, false');await until(()=>e.locator('.trouble').count(),x=>x===0);await wait(1500);await text().fill('end');await shows(e,/has ended/);ok('an app that ends leaves the text to be read',await e.getByLabel('What is not saved').inputValue()==='end');
  await wait(2500);await p.evaluate(()=>tab.leave_open());await p.reload();await shows(e,/has ended/);await put('apps/edit.tl',source.replaceAll('"Save"','"Keep"'));await shows(e,/Keep/);ok('what was typed is there after its app has ended',await until(()=>text().inputValue(),x=>x==='end')==='end'&&(await its()).unsaved);await text().fill('mine');await wait(300);
  await e.getByRole('button',{name:'Keep'}).click();ok('which saves it',await until(file,x=>x==='mine')==='mine'&&!(await until(its,x=>!x.unsaved)).unsaved);await e.getByRole('button',{name:'Saved'}).waitFor();
  await text().press('End');await text().pressSequentially(' too');await text().press('Control+s');ok('so does Ctrl-S',await until(file,x=>x==='mine too')==='mine too');await text().press('Control+z');ok('and Undo goes on after it',await text().inputValue()!=='mine too'&&(await its()).unsaved,await text().inputValue());
  ok('nothing of the person\'s own is in .old/',!await p.evaluate(()=>tab.kernel.bytes('.old/e.txt')));await p.evaluate(()=>tab.kernel.remove('apps/edit.tl'));
  // A file that goes stays in its editor. One whose name begins with a dot is followed as well. An agent's text leaves the old one, and Run runs.
  const edits=async name=>{await p.evaluate(name=>tab.edit(name),name);const at=p.locator(`textarea[data-path="${name}"]`);await at.waitFor();return at;};
  await put('gone.txt','here');const gone=await edits('gone.txt');await p.evaluate(()=>tab.kernel.remove('gone.txt'));await wait(1000);ok('a file that is removed stays in its editor',await gone.inputValue()==='here'&&await p.evaluate(()=>tab.desk.windows().find(w=>w.key==='edit gone.txt').unsaved));
  await put('.dots','one');const dots=await edits('.dots');await put('.dots','two');ok('a file with a dot is followed',await until(()=>dots.inputValue(),x=>x==='two')==='two');
  await put('a.txt','person');await edits('a.txt');const old=await p.evaluate(async()=>{const hand=tab.kernel.hand(),window=(await hand.act('look')).windows.find(w=>w.title==='a.txt').window;await hand.act('write',{window,text:'agent'});await hand.act('save',{window});const read=async name=>{const x=await tab.kernel.bytes(name);return x&&new TextDecoder().decode(x);};return[await read('a.txt'),await read('.old/a.txt')];});ok('what an agent saves leaves the old text',old[0]==='agent'&&old[1]==='person',old);
  // Who goes on typing while a text is saved has saved it all the same, and a table of Windows has its caret where the word goes.
  await put('s.txt','x');const s=await edits('s.txt');await s.press('End');await p.evaluate(()=>{const text=document.querySelector('textarea[data-path="s.txt"]'),types=c=>{text.setRangeText(c,text.value.length,text.value.length,'end');text.dispatchEvent(new Event('input',{bubbles:true}));};types('y');text.dispatchEvent(new KeyboardEvent('keydown',{key:'s',ctrlKey:true,cancelable:true}));types('z');});
  const its_text=name=>p.evaluate(async name=>{const x=await tab.kernel.bytes(name);return x&&new TextDecoder().decode(x);},name);ok('typing on does not make a save an app\'s',await until(()=>its_text('s.txt'),x=>x==='xy')==='xy'&&await its_text('.old/s.txt')==null&&await s.inputValue()==='xyz');
  await put('c.csv','a,b\r\nc,d\r\n,e\r\n');const c=await edits('c.csv');ok('the caret is where a word lacks',await c.evaluate(text=>text.selectionStart)===8,await c.evaluate(text=>text.selectionStart));
  await put('r.tl','print("ran", 42)');await edits('r.tl');await window(/^r\.tl/).getByRole('button',{name:'Run'}).click();ok('Run runs it',/ran\s42/.test(await until(()=>t.text(),x=>/ran\s42/.test(x),10000)),[await t.text(),await window(/^r\.tl/).innerText()]);
  await put('lfs.png','version https://git-lfs');await p.evaluate(()=>tab.desk.view('lfs.png'));ok('words with the name of a picture are words',/git-lfs/.test(await shows(window(/^lfs\.png$/),/git-lfs/)));
  await put('l.md','[no](nofile.md)');await p.evaluate(()=>tab.desk.view('l.md'));const l=window(/^l\.md$/);await shows(l,/no/);await l.locator('.link').click();ok('a link to no file says so',/There is no file nofile\.md/.test(await shows(l,/There is no file/)));
  console.log(n+' checks');await ctx.close();process.exit();
})().catch(e=>{console.log('ERROR',e.stack);process.exit(1);});
