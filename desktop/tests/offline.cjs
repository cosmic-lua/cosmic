// The page as an app: kept whole, started with no network, moved to a new version, and rid of its service worker.
const L=require('./lib.cjs'),fs=require('fs'),{execSync,spawn}=require('child_process');(async()=>{
const site=L.dir+'/site',d=L.dir+'/p1',tree=require('path').resolve(__dirname,'../..'),root=tree+'/desktop',page='/cmd/cosmic/static/desktop',sh=(c)=>execSync(c,{encoding:'utf8'}).trim();fs.rmSync(d,{recursive:true,force:true});fs.rmSync(site,{recursive:true,force:true});fs.mkdirSync(site);
// publish.sh asks that the engine of voice.js lies there; nothing here runs it.
const engine=site+'/'+/voice\/[0-9a-f]+\.wasm/.exec(fs.readFileSync(tree+page+'/voice.js','utf8'))[0];fs.mkdirSync(require('path').dirname(engine));fs.writeFileSync(engine,'');
const a=sh(`sh ${root}/publish.sh ${site}`);let server;const up=async()=>{server=spawn('node',[root+'/serve.mjs',site+'/','8092'],{stdio:'ignore'});await new Promise(r=>setTimeout(r,500))};await up();
process.env.URL='http://localhost:8092/your-terminal';let t=await L.open(d);await t.idle();const caches_=()=>t.p.evaluate(async()=>{const o={};for(const n of await caches.keys())o[n]=(await (await caches.open(n)).keys()).length;return JSON.stringify(o)}),version=()=>t.p.evaluate(()=>document.querySelector('script[src]').getAttribute('src'));
const settle=async()=>{let was;for(let i=0;i<40;i++){await t.p.waitForTimeout(500);const c=await caches_();if(c===was&&c!=='{}')return c;was=c}return 'never: '+was};
console.log('kept',await settle(),await version());server.kill();
for(let i=0;i<2;i++){const t0=Date.now();await t.p.reload();await t.idle();console.log('no network, prompt',Date.now()-t0,await version())}
await t.run('ls');await t.run('cosmic sql "SELECT count(*) FROM stars" stars.csv');await t.run('cosmic sky.tl');await t.run('open sky.svg');await t.run('guide');console.log('titles',await t.p.locator('.window h2').allInnerTexts());await t.p.waitForTimeout(1500);console.log('frame',await t.p.frames().at(-1).evaluate(()=>document.body.innerText.slice(0,40)).catch(e=>e.message),'guide',await t.p.locator('.guide button').count());
await t.ctx.close();t=await L.open(d);await t.idle();console.log('no network, new browser',await version());
// A new version.
const v2=L.dir+'/v2';fs.rmSync(v2,{recursive:true,force:true});for(const f of [page,'/desktop','/cmd/cosmic/tabos'])fs.cpSync(tree+f,v2+f,{recursive:true});fs.appendFileSync(v2+page+'/stars.js','// 2\n');const b=sh(`sh ${v2}/desktop/publish.sh ${site}`);await up();await t.p.reload();await t.idle();console.log('new version',await version()===b+'/app.js');await t.p.waitForTimeout(3000);console.log(await settle());
// The end of it.
fs.copyFileSync(tree+page+'/sw-off.js',site+'/sw.js');await t.p.reload();await t.idle();await t.p.waitForTimeout(3000);console.log('off: caches',await caches_(),'registered',await t.p.evaluate(async()=>(await navigator.serviceWorker.getRegistrations()).length));
await t.p.reload();await t.idle();await t.run('ls');await t.ctx.close();server.kill();fs.rmSync(v2,{recursive:true})})().catch(e=>{console.log(e);process.exit(1)})
