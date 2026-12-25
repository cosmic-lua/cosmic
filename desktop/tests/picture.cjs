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

 let got=await run(D+'local w = d.draw({title="Two", width=640, height=480, html=[[<style>html,body{margin:0;height:100%} .a{background:rgb(200,30,30);height:50vh} body{background:rgb(20,120,40)}</style><div class=a></div><canvas id=c width=100 height=100 style="position:absolute;right:0;bottom:0"></canvas><script>c.getContext("2d").fillStyle="rgb(30,40,250)";c.getContext("2d").fillRect(0,0,100,100)</script>]]})\nHost.show(d.picture({window=w.window}))\nprint("shown", #w.problems)');
 ok('a drawing is shown to its agent',/shown\s+0/.test(got.said)&&play.shown?.length===1&&!got.asked.length,got);
 let one=await seen(play.shown[0],[[.3,.2],[.3,.8],[.97,.95]]);save('picture',play.shown[0]);
 ok('as it looks, with what a script drew',near(one.at[0],[200,30,30])&&near(one.at[1],[20,120,40])&&near(one.at[2],[30,40,250]),one);
 const size=await within(()=>[innerWidth,innerHeight]);ok('in the size that the person sees',one.size.join()===size.join(),[one.size,size]);

 got=await run(D+'local w = d.draw({title="Typed", html=[[<body style="margin:0"><input id=i style="width:300px"><div id=s style="height:100px;overflow:auto"><div style="height:200px;background:rgb(250,0,0)"></div><div style="height:400px;background:rgb(0,0,250)"></div></div><p style="color:var(--ink)">&amp; é \u{1F600}</p>]]})\nd.script({window=w.window, js="i.value = \'typed\'; s.scrollTop = 250"})\nHost.show(d.picture({window=w.window}))');
 one=await seen(play.shown.at(-1),[[.5,.14]]);save('typed',play.shown.at(-1));
 ok('as it is scrolled',near(one.at[0],[0,0,250]),one);
 got=await run(D+'print(pcall(d.picture, {window=1}))\nHost.show("no")');
 ok('no picture of a terminal, and none of words',/false.*no drawing of yours/.test(got.said)&&/not an image/.test(got.said),got.said);

 got=await run(D+'assert(Fs.mkdirs("components"))\nassert(Fs.write("components/tag.html", "<!-- a tag: text -->\\n<em class=t>{{text}}</em>"))\nassert(Fs.write("components/tag.css", ".t { color: rgb(1, 2, 3) }"))\nlocal w = d.draw({title="Parts", html="<c-card title=Orders><c-stat value=17 label=open /><c-tag text=new /></c-card><c-gone/>"})\nprint(w.file, table.concat(w.problems, "|"))');
 ok('a component that is not there is told',/parts\.html\s+there is no component c-gone: there are c-bar, c-card, c-note, c-stat, c-tag/.test(got.said),got.said);
 const look=()=>{const e=document.querySelector('em.t');return e&&[document.querySelector('.c-card h3').textContent,document.querySelector('.c-stat b').textContent,e.textContent,getComputedStyle(e).color].join('|');};
 ok('the others are made whole',await within(look)==='Orders|17|new|rgb(1, 2, 3)',await within(look));
 ok('the file keeps the tags',await p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('parts.html')).includes('<c-stat value=17')));
 // The next session is told of them, without a file of theirs being read.
 await run('print(1)');
 ok('a new session knows of them',/Components of theirs: \\?"c-bar: .*c-tag: a tag: text/.test(t.system()),t.system().slice(-900));
 await t.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
