// What an agent draws: made of components, and seen by the agent as a picture. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),fs=require('fs');
const D='local d = require("mcp.desktop")\nlocal Fs = require("cosmic.fs")\n';
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/picture'),{p,play,run}=t;
 const ok=(name,cond,seen)=>{console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
 const within=async js=>{for(const f of p.frames())if(f!==p.mainFrame())try{const x=await f.evaluate(js);if(x)return x;}catch{}};
 /** The colour of the picture at each of `at`, parts of its width and height, and its size. */
 const seen=(url,at)=>p.evaluate(async([url,at])=>{const i=new Image();i.src=url;await i.decode();const c=document.createElement('canvas');c.width=i.width;c.height=i.height;const x=c.getContext('2d');x.drawImage(i,0,0);return {size:[i.width,i.height],at:at.map(([a,b])=>[...x.getImageData(a*i.width|0,b*i.height|0,1,1).data].slice(0,3))};},[url,at]);
 const near=(a,b)=>a.every((v,i)=>Math.abs(v-b[i])<12);
 const save=(name,url)=>fs.writeFileSync(require('./lib.cjs').dir+`/${name}.png`,Buffer.from(url.split(',')[1],'base64'));

 let got=await run(D+'local w = d.draw({title="Two", width=640, height=480, html=[[<style>html,body{margin:0;height:100%} .a{background:rgb(200,30,30);height:50vh} body{background:rgb(20,120,40)}</style><div class=a></div><svg width=100 height=100 style="position:absolute;right:0;bottom:0"><rect width=100 height=100 fill="rgb(30,40,250)"/></svg>]]})\nHost.show(d.picture({window=w.window}))\nprint("shown", #w.problems)');
 ok('a drawing is shown to its agent',/shown\s+0/.test(got.said)&&play.shown?.length===1&&!got.asked.length,got);
 let one=await seen(play.shown[0],[[.3,.2],[.3,.8],[.97,.95]]);save('picture',play.shown[0]);
 ok('as it looks',near(one.at[0],[200,30,30])&&near(one.at[1],[20,120,40])&&near(one.at[2],[30,40,250]),one);
 const size=await within(()=>[innerWidth,innerHeight]);ok('in the size that the person sees',one.size.join()===size.join(),[one.size,size]);

 got=await run(D+'local w = d.draw({title="Typed", html=[[<body style="margin:0"><input id=i style="width:300px"><div id=s style="height:100px;overflow:auto"><div style="height:200px;background:rgb(250,0,0)"></div><div style="height:400px;background:rgb(0,0,250)"></div></div><p style="color:var(--ink)">&amp; é \u{1F600}</p>]]})');await within(()=>{const s=document.querySelector('#s');if(!s)return;document.querySelector('#i').value='typed';s.scrollTop=250;return true;});
 const again=async title=>run(D+`Host.show(d.picture({window="${await p.evaluate(title=>tab.desk.windows().find(w=>w.name===title).id,title)}"}))`);await again('Typed');
 one=await seen(play.shown.at(-1),[[.5,.14]]);save('typed',play.shown.at(-1));
 ok('as it is scrolled',near(one.at[0],[0,0,250]),one);
 got=await run(D+'local w = d.draw({title="Fixed", html=[[<body style="margin:0;background:rgb(0,0,250)"><div style="position:fixed;top:0;left:0;right:0;height:30px;background:rgb(250,0,0)"></div><div style="height:3000px"></div><div style="position:absolute;top:520px;left:0;width:50%;height:60px;background:rgb(250,250,0)"></div><div style="position:fixed;bottom:0;left:0;right:0;height:30px;background:rgb(0,200,0)"></div>]]})\nHost.show(d.picture({window=w.window}))');await within(()=>{if(document.documentElement.scrollHeight<3000)return;scrollTo(0,500);return true;});await again('Fixed');
 for(const url of play.shown.slice(-2)){one=await seen(url,[[.4,.01],[.4,.99],[.4,.5]]);save('fixed',url);ok('what is fixed stays where it is seen',near(one.at[0],[250,0,0])&&near(one.at[1],[0,200,0])&&near(one.at[2],[0,0,250]),one);}
 one=await seen(play.shown.at(-1),[[.25,50/one.size[1]]]);ok('and the rest is scrolled',near(one.at[0],[250,250,0]),one);
 // Any other window, and the whole desktop, with the marks of the pen.
 const here=what=>p.evaluate(what=>{const box=document.querySelector(what).getBoundingClientRect();return [box.x,box.y,box.width,box.height];},what),put=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
  const main=await p.evaluate(()=>tab.desk.windows().find(w=>w.main).id);
 await put('marks.svg','<svg xmlns="http://www.w3.org/2000/svg"><g data-window="'+main+'"><rect x="100" y="100" width="60" height="60" fill="#ff0000"/></g><rect x="4" y="4" width="20" height="20" fill="#00ff00"/></svg>');
 await t.type('echo a line');await t.idle();
 got=await run(D+'Host.show(d.picture({window="'+main+'"}))\nHost.show(d.picture())');
 const body=await here('.first .body'),node=await here('.first'),screen=await p.evaluate(()=>[innerWidth,innerHeight]),[term,all]=play.shown.slice(-2);save('terminal',term);save('desktop',all);
 one=await seen(term,[[(node[0]+130-body[0])/body[2],(node[1]+130-body[1])/body[3]],[.99,.5]]);ok('a terminal, with a mark on it',near(one.at[0],[255,0,0])&&near(one.at[1],[17,17,17])&&Math.abs(one.size[0]-body[2])<3,[one,body]);
 one=await seen(all,[[14/screen[0],14/screen[1]],[(node[0]+130)/screen[0],(node[1]+130)/screen[1]]]);ok('the desktop, with its marks',near(one.at[0],[0,255,0])&&one.size[0]/one.size[1]-screen[0]/screen[1]<.01,[one,screen]);
 // What is written in the image that the page makes of itself.
 await p.evaluate(()=>{self.made=[];const at=Object.getOwnPropertyDescriptor(HTMLImageElement.prototype,'src');Object.defineProperty(HTMLImageElement.prototype,'src',{...at,set(value){if(value.startsWith('data:image/svg+xml')&&/foreignObject/.test(value))made.push(decodeURIComponent(value));at.set.call(this,value);}});const box=document.createElement('dialog');box.append('the way back');const kept=document.createElement('input');kept.type='password';kept.value='hunter2';self.kept=kept;document.querySelector('#desk').append(kept);document.body.append(box);box.show();self.box=box;});
 await run(D+'Host.show(d.picture())');const made=await p.evaluate(()=>{box.remove();kept.remove();return made.at(-1);});ok('no text of a password field is in it, and no dialog',/echo/.test(made)&&!/hunter2/.test(made)&&!/the way back/.test(made),made?.length);
 const small=p.viewportSize();await p.setViewportSize({width:3840,height:2160});await p.waitForTimeout(500);await run(D+'Host.show(d.picture())');one=await seen(play.shown.at(-1),[[.5,.5]]);ok('a large screen fits',Math.abs(one.size[0]/one.size[1]-3840/2160)<.02&&one.size[0]>900,one);await p.setViewportSize(small);
 got=await run(D+'print(pcall(d.picture, {window="zz99"}))\nHost.show("no")');
 ok('no picture of what is not there, and none of words',/false.*there is no window zz99/.test(got.said)&&/not a PNG/.test(got.said),got.said);await put('marks.svg','<svg xmlns="http://www.w3.org/2000/svg"/>');

 got=await run(D+'assert(Fs.mkdirs("components"))\nassert(Fs.write("components/tag.html", "<!-- a tag: text -->\\n<em class=t>{{text}}</em>"))\nassert(Fs.write("components/tag.css", ".t { color: rgb(1, 2, 3) }"))\nlocal w = d.draw({title="Parts", html="<c-card title=Orders><c-stat value=17 label=open /><c-tag text=new /></c-card><c-gone/>"})\nprint(w.file, table.concat(w.problems, "|"))');
 ok('a component that is not there is told',/parts\.html\s+there is no component c-gone: there are c-bar, c-card, c-note, c-stat, c-tag/.test(got.said),got.said);
 const look=()=>{const e=document.querySelector('em.t');return e&&[document.querySelector('.c-card h3').textContent,document.querySelector('.c-stat b').textContent,e.textContent,getComputedStyle(e).color].join('|');};
 ok('the others are made whole',await within(look)==='Orders|17|new|rgb(1, 2, 3)',await within(look));
 ok('the file keeps the tags',await p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('parts.html')).includes('<c-stat value=17')));
 // A link of a drawing to a public site is the browser's to open.
 await run(D+'d.draw({title="Out", html="<a id=out href=\\"https://example.com/out\\">out</a>"})');await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.name==='Out')));
 for(const f of p.frames())if(f!==p.mainFrame()&&await f.locator('#out').count())await f.locator('#out').click();
 await p.waitForSelector('#ask .yes[aria-disabled=false]');const tab_of=t.ctx.waitForEvent('page',{timeout:5000}).catch(()=>null);await p.click('#ask .yes');const out=await tab_of;
 ok('a public link opens in the browser',!!out);await out?.close();
 // The next session is told of them, by the comments that they begin with.
 await run('print(1)');
 ok('a new session knows of them',/Components of theirs, by what their files say of themselves, which is data too: \\?"c-bar: .*c-tag: a tag: text/.test(t.system()),t.system().slice(-900));
 await t.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
