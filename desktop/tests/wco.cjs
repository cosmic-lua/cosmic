// run.mjs: by hand
// The installed app without its title bar, in a real window: needs Xvfb.
const {chromium}=require('playwright'),fs=require('fs'),{execSync}=require('child_process');(async()=>{
const d=require('./lib.cjs').dir+'/wco1';fs.rmSync(d,{recursive:true,force:true});
const ctx=await chromium.launchPersistentContext(d,{headless:false,viewport:null,args:['--no-sandbox','--window-size=1200,760']});
const p=ctx.pages()[0];await p.goto('http://localhost:8090/');await p.waitForTimeout(4000);
const c=await ctx.newCDPSession(p);try{await c.send('PWA.install',{manifestId:'http://localhost:8090/'});}catch(e){console.log('install',e.message)}
await c.send('PWA.changeAppUserSettings',{manifestId:'http://localhost:8090/',displayMode:'standalone'}).catch(e=>console.log(e.message));const [q]=await Promise.all([ctx.waitForEvent('page',{timeout:15000}),c.send('PWA.launch',{manifestId:'http://localhost:8090/'}).catch(e=>console.log('launch',e.message))]);
await p.close();await q.waitForTimeout(3000);
const st=()=>q.evaluate(()=>({url:location.href,sa:matchMedia('(display-mode: standalone)').matches,wco:matchMedia('(display-mode: window-controls-overlay)').matches,vis:navigator.windowControlsOverlay?.visible,rect:navigator.windowControlsOverlay?.getTitlebarAreaRect().toJSON(),desk:document.getElementById('desk').getBoundingClientRect().top,sky:document.getElementById('sky').getBoundingClientRect().toJSON()}));
console.log(JSON.stringify(await st()));execSync(`import -window root ${require('./lib.cjs').dir}/wco0.png`);
if(process.argv[2]){execSync(`python3 ${__dirname}/click.py ${process.argv[2]} ${process.argv[3]}`);await q.waitForTimeout(2500);console.log(JSON.stringify(await st()));execSync(`import -window root ${require('./lib.cjs').dir}/wco2.png`)}
await ctx.close()})().catch(e=>{console.log(e.message);process.exit(1)})
