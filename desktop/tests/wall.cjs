// A page that an agent drew reaches nothing outside, by a connection alone neither: a server here counts them. Each way is drawn in a page of its
// own, with a port of its own, as a connection that waits is used again. The whole Chromium is needed: the shell that Playwright takes for itself connects ahead for no page. BROWSER names another.
const L=require('./lib.cjs'),assert=require('assert'),fs=require('fs'),net=require('net');(async()=>{
let conns=0,port=+(process.env.WALL??18100);const said=[];
const listen=()=>new Promise(done=>{const server=net.createServer(s=>{conns++;s.on('data',d=>said.push(d.toString().split('\r\n')[0]));s.on('error',()=>{});}).listen(++port,'127.0.0.1',()=>done(server));});
const d=L.dir+'/wall';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d,/^(firefox|webkit)$/.test(process.env.BROWSER??'')?{}:{channel:'chromium'}),{p}=t;await t.idle();
const O='http://127.0.0.1:PORT/',LINK=`<link rel=preconnect href="${O}">`,bare=LINK.replace(/"/g,''),RAN=`document.title='it ran';location.href='${O}ran'`,said_in=text=>text.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
const WAYS={
 // Scripts, in each place that may hold one.
 script:`<script>${RAN}</script>`,module:`<script type=module>${RAN}</script>`,far:`<script src="${O}"></script>`,loaded:`<body onload="${RAN}">`,failed:`<img src="data:image/png,x" onerror="${RAN}">`,svg_loaded:`<svg onload="${RAN}"><script>${RAN}</script></svg>`,
 opened:`<details open ontoggle="${RAN}">x</details>`,focused:`<input autofocus onfocus="${RAN}">`,animated:`<style>@keyframes a{}b{animation:a 1s}</style><b onanimationstart="${RAN}">x</b>`,begun:`<svg><animate attributeName=x dur=1s onbegin="${RAN}"/><a href="#"><set attributeName=href to="javascript:${RAN}"/></a></svg>`,
 framed:`<iframe srcdoc="${said_in(`<script>${RAN}</script>${LINK}`)}"></iframe>`,frame_to:`<iframe src="${O}"></iframe><iframe src="javascript:${RAN}"></iframe>`,frames:`<html><frameset><frame src="${O}"></frameset>`,object:`<object data="${O}"></object><embed src="${O}">`,template:`<template><img src="${O}"></template><div><template shadowrootmode=open>${LINK}<img src="${O}"></template></div>`,
 // What a browser loads, or connects to ahead, for markup alone.
 link:LINK,links:['prefetch','preload','dns-prefetch','modulepreload','prerender','stylesheet','icon','manifest'].map(rel=>`<link rel=${rel} as=image href="${O}${rel}">`).join(''),rules:`<script type=speculationrules>{"prefetch":[{"source":"list","urls":["${O}rules"]}]}</script>`,map:`<script type=importmap>{"imports":{"a":"${O}"}}</script><script type=module>import 'a'</script>`,
 refresh:`<meta http-equiv=refresh content="0;url=${O}">`,base:`<base href="${O}"><img src=a.png><a href=b>b</a>`,csp:`<meta http-equiv=Content-Security-Policy content="img-src *; report-uri ${O}"><img src="${O}">`,
 image:`<img src="${O}"><img srcset="${O} 2x"><picture><source srcset="${O}"><img></picture><input type=image src="${O}"><video poster="${O}" src="${O}" autoplay></video><audio src="${O}" autoplay></audio>`,
 svg:`<svg><image href="${O}"/><use href="${O}#a"/><feImage href="${O}"/><rect fill="url(${O}#a)" filter="url('${O}#b')" mask="url(${O}#c)" width=9 height=9 /><foreignObject><img src="${O}"></foreignObject></svg>`,
 style:`<style>@import "${O}";@import url(${O});@font-face{font-family:q;src:url(${O})}body{font-family:q;background:url(${O});cursor:url(${O}),auto}p::before{content:url(${O})}ul{list-style:url(${O})}</style><p>x</p><ul><li>x</ul>`,
 escaped:`<style>body{background:\\75rl(${O});background-image:image-set("${O}" 1x)}@\\69mport "${O}";b{background:u\\72l("${O}")}/*</style><b style="background:\\75 rl(${O})">x</b>`,styled:`<b style="background:url(${O});border-image:url('${O}')">x</b><table background="${O}"><tr><td background="${O}">x</table><body background="${O}">`,
 // What reads in another way when scripts may run, or when it is read again.
 noscript:`<noscript><p title="</noscript>${bare}"></noscript>`,math:`<math><mtext><table><mglyph><style><!--</style><img title="--&gt;&lt;/mglyph&gt;${said_in(bare)}">`,svg_style:`<svg><style><a title="</style>${bare}">`,plaintext:`<xmp><p title="</xmp>${bare}"></xmp>`,
 form:`<form action="${O}" id=f><button autofocus>x</button></form><input form=f formaction="${O}" type=submit>`,
};
const leaks=[],only=process.env.ONLY?.split(',');
const drawn=async(html,ms=350)=>{await p.evaluate(h=>tab.desk.draw(null,'wall',h,null),html);await p.waitForTimeout(ms);return p.frames().at(-1);};
for(const [name,html] of Object.entries(WAYS)){if(only&&!only.includes(name))continue;conns=0;said.length=0;await listen();const f=await drawn(html.replaceAll('PORT',port),+(process.env.WAIT??350));
 const ran=await f.evaluate(()=>document.title==='it ran'||!!document.querySelector('script, iframe, link, meta, base, object, embed, template')).catch(e=>e.message);if(ran)console.log('RAN',name,ran);if(conns||ran){leaks.push(name);console.log('LEAK',name,conns,said.join());}}
if(!only){
// What such a page is to show, it shows, and a name in it hides nothing of it.
let f=await drawn(`<!doctype html><title>A title</title><style>b{color:rgb(1,2,3)}</style><body class=k><h1>Title</h1><b onclick="1">bold</b><svg viewBox="0 0 9 9"><circle r="4"/></svg><table><tr><td colspan=2>cell</table><form><input name=attributes><input name=childNodes><input name=nodeType><input name=localName><i>in a form</i></form><img name=documentElement><img name=title><img name=body><a href="#x">to</a><p id=x style="margin-top:3000px">x</p>`);
assert.deepEqual(await f.evaluate(()=>[document.title,document.compatMode,getComputedStyle(document.querySelector('b')).color,document.body.className,document.querySelector('circle') instanceof SVGCircleElement,document.querySelector('td').colSpan,document.querySelector('i').textContent]),['A title','CSS1Compat','rgb(1, 2, 3)','k',true,2,'in a form']);
await f.locator('a').click();await p.waitForTimeout(300);assert(await f.evaluate(()=>scrollY>500),'a link to a place in the page goes there');
const w=`[...tab.desk.windows()].findLast(w=>w.kind?.()==='drawing')`;assert.match(await p.evaluate(`${w}.problems.join('|')`),/^its scripts do not run/);assert.match(await p.evaluate(`${w}.pictured().then(got=>got.type)`),/^image\//,'it draws a picture of itself');
// A link out is asked about, and nothing connects before: a press that is held is enough for Chromium.
conns=0;await listen();f=await drawn(`<a href="${O}away">away</a>`.replaceAll('PORT',port));const link=f.locator('a');await link.hover();await p.mouse.down();await p.waitForTimeout(400);await p.mouse.up();await p.waitForFunction(()=>!document.getElementById('ask').hidden,null,{timeout:5000});
assert.match(await p.locator('#ask .text').innerText(),new RegExp(`Go to http://127\\.0\\.0\\.1:${port}/away \\?`));assert.equal(conns,0);await p.waitForSelector('#ask .no[aria-disabled=false]');await p.click('#ask .no');
// So does an HTML file, and it says so.
await p.evaluate(()=>tab.kernel.write('own.html',new TextEncoder().encode('<h1>Own</h1><script>document.body.append("it ran")</script>')));await p.evaluate(()=>tab.desk.view('own.html'));await p.locator('.still').waitFor();assert.equal(await p.frames().at(-1).locator('body').innerText(),'Own');}
console.log('leaks',JSON.stringify(leaks));if(process.env.EXPECT!=='leaks')assert.deepEqual(leaks,[]);
console.log('PASS');await t.ctx.close();process.exit(0)})().catch(e=>{console.log(e);process.exit(1)});
