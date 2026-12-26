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
  await e.getByRole('button',{name:'Keep'}).click();ok('which saves it',await until(file,x=>x==='mine')==='mine'&&!(await until(its,x=>!x.unsaved)).unsaved);await e.getByRole('button',{name:'Saved'}).waitFor();
  await text().press('End');await text().pressSequentially(' too');await text().press('Control+s');ok('so does Ctrl-S',await until(file,x=>x==='mine too')==='mine too');await text().press('Control+z');ok('and Undo goes on after it',await text().inputValue()!=='mine too'&&(await its()).unsaved,await text().inputValue());
  ok('nothing of the person\'s own is in .old/',!await p.evaluate(()=>tab.kernel.bytes('.old/e.txt').then(x=>x&&new TextDecoder().decode(x)==='mine')));await p.evaluate(()=>tab.kernel.remove('apps/edit.tl'));
  console.log(n+' checks');await ctx.close();process.exit();
})().catch(e=>{console.log('ERROR',e.stack);process.exit(1);});
