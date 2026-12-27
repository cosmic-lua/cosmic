// run.mjs: by hand
// What desktop/dev.tl does with a saved file. It edits files of this tree, and puts them back: `node desktop/tests/dev.cjs`.
const {spawn}=require('child_process'),fs=require('fs'),path=require('path'),assert=require('assert');
const tree=path.resolve(__dirname,'../..'),page=tree+'/cmd/cosmic/static/desktop/',teal=tree+'/cmd/cosmic/tabos/commands.tl',PORT=8094,WORDS='with the cosmic that serves this page';
process.env.URL=`http://localhost:${PORT}/`;
const {open,dir}=require('./lib.cjs'),held=new Map();
const edit=(file,change)=>{const text=held.get(file)??fs.readFileSync(file,'utf8');held.set(file,text);const next=change(text);assert(next!==text);fs.writeFileSync(file,next);};
const back=()=>{for(const [file,text] of held)fs.writeFileSync(file,text);held.clear();};
(async()=>{
 const server=spawn(tree+'/bin/cosmic',['desktop/dev.tl',String(PORT)],{cwd:tree,stdio:['ignore','pipe','inherit']});let ctx;
 try{
  await new Promise((done,fail)=>{server.stdout.on('data',data=>String(data).includes('the desktop is at')&&done());server.on('exit',()=>fail(new Error('dev.tl ended')));});
  let p,run,idle;({ctx,p,run,idle}=await open(fs.mkdtempSync(dir+'/dev-')));await idle();
  /** Waits for the page that comes after `change`. */
  const again=async change=>{await p.evaluate(()=>{self.before=true;});change();await p.waitForFunction(()=>!self.before,null,{timeout:20000});await idle();};
  await p.evaluate(()=>{self.before=true;});
  edit(page+'style.css',text=>text+'\nbody{--probe:7}\n');
  await p.waitForFunction(()=>getComputedStyle(document.body).getPropertyValue('--probe')==='7');
  assert(await p.evaluate(()=>self.before),'a stylesheet loads no page');
  await p.waitForFunction(()=>document.querySelectorAll('link[rel=stylesheet]').length===1);
  await again(()=>edit(page+'bar.js',text=>'globalThis.probe=1;\n'+text));
  assert.equal(await p.evaluate(()=>globalThis.probe),1);
  await again(()=>edit(teal,text=>text.replace(WORDS,'PROBE')));
  assert((await run('cosmic desktop status')).includes('PROBE'),'the program has the new module');
  await p.evaluate(()=>{self.before=true;});
  edit(teal,text=>text.replace(`"${WORDS}`,`nope .. "${WORDS}`));
  await p.waitForFunction(()=>document.querySelector('body > pre')?.textContent.includes('nope'));
  assert(await p.evaluate(()=>self.before),'what does not compile loads no page');
  await again(back);
  assert.equal(await p.locator('body > pre').count(),0);
  // Two that are saved at once see each other, though the first in their order needs the second.
  const menu=tree+'/cmd/cosmic/tabos/menu.tl';
  await again(()=>{edit(teal,text=>text.replace(`news = "${WORDS}`,'news = Menu.probe .. "').replace('\nlocal ','\nlocal Menu = require("cmd.cosmic.tabos.menu")\nlocal '));edit(menu,text=>text.replace(/\nreturn (\w+)\s*$/,'\n$1.probe = "TWO"\nreturn $1\n').replace(/\nlocal record (\w+)\n/,'\nlocal record $1\n  mut probe: string\n'));});
  assert((await run('cosmic desktop status')).includes('TWO'));
  await again(back);
  // A note is kept, and what is typed stays through a reload.
  const notes=tree+'/desktop/notes.jsonl',box=p.getByRole('textbox',{name:'Note',exact:true});
  await box.fill('half a no');await again(()=>edit(page+'bar.js',text=>text+'\n'));
  assert.equal(await box.inputValue(),'half a no');assert(await box.evaluate(node=>document.activeElement===node));
  try{
   await box.press('End');await p.keyboard.type('te');await p.keyboard.press('Enter');
   await p.waitForFunction(()=>[...document.querySelectorAll('form [role=status]')].some(node=>node.textContent==='Saved: half a note'));
   const note=JSON.parse(fs.readFileSync(notes,'utf8').trim().split('\n').at(-1));
   assert.equal(note.note,'half a note');assert.equal(note.window,'Terminal');assert.equal(await box.inputValue(),'');
   if(process.env.SHOT)await p.screenshot({path:process.env.SHOT});
  }finally{if(fs.existsSync(notes))fs.writeFileSync(notes,fs.readFileSync(notes,'utf8').split('\n').filter(line=>!line.includes('"half a note"')).join('\n'));}
  console.log('OK');
 }finally{back();server.removeAllListeners('exit');server.kill();await ctx?.close();}
})().catch(error=>{console.error(error);process.exit(1);});
