// Pictures: shown in the terminal and in windows, dropped, pasted, named to a program; and what hostile bytes do.
const L=require('./lib.cjs'),fs=require('fs'),zlib=require('zlib'),assert=require('assert');
const crc=b=>{const o=Buffer.alloc(4);o.writeUInt32BE(zlib.crc32(b));return o},chunk=(k,d)=>{const n=Buffer.alloc(4);n.writeUInt32BE(d.length);const b=Buffer.concat([Buffer.from(k),d]);return Buffer.concat([n,b,crc(b)])};
const png=(w,h)=>{const head=Buffer.alloc(13);head.writeUInt32BE(w);head.writeUInt32BE(h,4);head[8]=8;head[9]=2;const rows=Buffer.alloc(h*(1+w*3));for(let y=0;y<h;y++)for(let x=0;x<w;x++){const at=y*(1+w*3)+1+x*3;rows[at]=x*255/w;rows[at+1]=y*255/h;rows[at+2]=160}
 return Buffer.concat([Buffer.from('\x89PNG\r\n\x1a\n','latin1'),chunk('IHDR',head),chunk('IDAT',zlib.deflateSync(rows)),chunk('IEND',Buffer.alloc(0))])};
const SVG='<svg xmlns="http://www.w3.org/2000/svg" width="50" height="50"><script>parent.pwned=1;top.pwned=1</script><rect width="50" height="50" fill="red"/></svg>';
(async()=>{fs.rmSync('/tmp/w/d/i',{recursive:true,force:true});const t=await L.open('/tmp/w/d/i',{viewport:{width:1440,height:860}}),{p}=t;await p.waitForFunction(()=>/Drew/.test(document.querySelector('.term')?.innerText));await t.idle();
 // Gives `files` to the element `at` by an event of the kind `kind`.
 const give=(kind,at,files,text)=>p.evaluate(([kind,at,files,text])=>{const d=new DataTransfer();for(const [name,body] of files)d.items.add(new File([Uint8Array.from(atob(body),c=>c.charCodeAt(0))],name));if(text)d.setData('text/plain',text);
  const on=[...document.querySelectorAll(at)].at(-1);const e=kind==='paste'?new ClipboardEvent('paste',{clipboardData:d,bubbles:true,cancelable:true}):new DragEvent(kind,{dataTransfer:d,bubbles:true,cancelable:true});return !on.dispatchEvent(e)},[kind,at,files.map(([n,b])=>[n,Buffer.from(b).toString('base64')]),text]);
 const heads=()=>p.evaluate(()=>[...document.querySelectorAll('.window h2')].map(h=>h.textContent)), names=()=>p.evaluate(async()=>(await tab.cosmic('files')).files.map(f=>f.path).filter(n=>!n.startsWith('.')));
 const line=()=>p.locator('.live input').last().inputValue(), soon=(f,...a)=>p.waitForFunction(f,...a,{timeout:15000}), close=n=>p.evaluate(n=>{for(const w of document.querySelectorAll('.window'))if(w.querySelector('h2').textContent.startsWith(n))w.querySelector('.close').click()},n);
 const kept=async n=>{for(let i=0;!(await names()).includes(n);i++){assert(i<100,n+' was not kept');await p.waitForTimeout(100)}};
 const pic=png(640,400);
 assert(await give('dragover','#desk',[['grad.png',pic]]));assert(await p.evaluate(()=>document.body.classList.contains('drag')));
 assert(await give('drop','#desk',[['grad.png',pic]]));await soon(()=>document.querySelector('.picture')?.naturalWidth===640);
 assert((await heads()).some(h=>h==='grad.png  640 × 400'),await heads());assert(!await p.evaluate(()=>document.body.classList.contains('drag')));await p.screenshot({path:'/tmp/w/i1.png'});
 // The same name again, a paste, and names that would hide a file or leave the directory.
 await give('paste','.live input',[['grad.png',pic]]);await kept('grad-2.png');
 await give('drop','#desk',[['.bashrc','x'],['../.root/x','y'],['notes.txt','hello']]);await kept('notes.txt');
 console.log(await names());assert(!(await p.evaluate(async()=>(await tab.cosmic('files')).files.map(f=>f.path))).some(n=>/^\.(bash|\.)/.test(n)));
 await close('grad');await close('Files');
 // A line that is begun takes the name; text beside a picture is text.
 await p.locator('.live input').last().fill('cosmic image ');await give('drop','.term',[['a b(1).png',png(100,300)]]);await soon(()=>[...document.querySelectorAll('.live input')].at(-1).value.includes('1'));
 assert.equal(await line(),'cosmic image a\\ b\\(1\\).png ');assert(!await give('paste','.live input',[['image.png',pic]],'cells'));
 await p.keyboard.press('Enter');await p.waitForTimeout(200);await t.idle();console.log(await t.text());await t.run('cosmic image grad.png');await t.run('cosmic image grad.png | cat');
 const shown=await p.evaluate(()=>[...document.querySelectorAll('.term img')].map(i=>[i.naturalWidth,i.naturalHeight,Math.round(i.getBoundingClientRect().width),Math.round(i.getBoundingClientRect().height)]));console.log(shown);assert.equal(shown.length,2);await p.screenshot({path:'/tmp/w/i2.png'});
 // A program prints pictures by the module, in parts that come apart.
 await p.evaluate(()=>tab.cosmic('write',{path:'p.tl',body:btoa(`local Image = require("cosmic.image")\nlocal Fs = require("cosmic.fs")\nlocal text = assert(Image.text({ width = 64, height = 64, rgba = string.rep("\\0\\128\\255\\255", 4096) }))\nfor i = 1, #text, 7 do\n  local _, _ = Fs.stdout:write(text:sub(i, i + 6))\nend\nprint("after")`)}));
 console.log(await t.run('cosmic p.tl'));assert.equal(await p.locator('.term img').count(),3);
 // Hostile: an SVG by a picture's name, a size of 2^62, an escape with no end, other things of the protocol.
 await p.evaluate(svg=>{const s=tab.front(),b=btoa(svg);s.print('\x1b_Ga=T,f=100;'+b+'\x1b\\');s.print('\x1b_Ga=T,f=100,t=f;'+btoa('/etc/passwd')+'\x1b\\');const n=atob('iVBORw0KGgoAAAANSUhEUn///////////////w==');s.print('\x1b_Ga=T,f=100;'+btoa(n)+'\x1b\\');s.print('\x1b_Ga=T,f=100;"onerror=x\x1b\\')},SVG);
 assert.equal(await p.locator('.term img').count(),3);
 const took=await p.evaluate(()=>{const at=performance.now();tab.front().print('\x1b_G'+'a'.repeat(2e5)+';!\x1b\\');tab.front().print('\x1b_G'+'a'.repeat(6e4)+';!\x1b\\');return performance.now()-at});assert(took<200,'slow: '+took);
 await p.evaluate(()=>tab.cosmic('write',{path:'e.txt',body:btoa('x\x1b_Gno end')}));await t.run('cat e.txt');await t.run('echo alive');assert((await t.text()).trimEnd().endsWith('$'),'the prompt is lost');
 await give('drop','#desk',[['evil.png',SVG]]);await soon(()=>[...document.querySelectorAll('.window h2')].some(h=>h.textContent==='Files'));await t.run('open evil.png');await p.waitForTimeout(800);
 assert.equal(await p.evaluate(()=>self.pwned),undefined);await t.run('open grad.png');await soon(()=>document.querySelector('.picture'));
 await give('drop','#desk',[['cut.png',pic.subarray(0,20)]]);await soon(()=>[...document.querySelectorAll('.window .empty')].some(e=>/damaged/.test(e.textContent)));
 // Names that a shell would read otherwise: a space of macOS, an option, a line's end of Unicode.
 await p.locator('.live input').last().fill('cosmic image ');await give('drop','.term',[['at 4\u202fPM.png',png(20,20)],['--x.png',png(20,20)],['a\u2028b.png',png(20,20)]]);await soon(()=>[...document.querySelectorAll('.live input')].at(-1).value.includes('a-b'));
 const n=await p.locator('.term img').count();await p.keyboard.press('Enter');await t.idle();assert.equal(await p.locator('.term img').count(),n+3);
 // Pictures of few bytes and many pixels do not pile up.
 await p.evaluate(b=>{for(let i=0;i<200;i++)tab.front().print('\x1b_Ga=T,f=100;'+b+'\x1b\\')},(()=>{const b=Buffer.from(png(1,1));b.writeUInt32BE(8000,16);b.writeUInt32BE(8000,20);return b.toString('base64')})());assert(await p.locator('.term img').count()<20);
 // While the key is asked for, a drop writes nothing in its field.
 await t.type('cat e.txt; cosmic key openrouter');await soon(()=>tab.front().asking);assert((await t.text()).includes('OpenRouter key (sk-or'));await give('drop','.term',[['k.png',pic]]);await p.waitForTimeout(500);assert.equal(await line(),'');
 await p.screenshot({path:'/tmp/w/i3.png'});await t.ctx.close();console.log('PASS')})().catch(e=>{console.log(e);process.exit(1)});
