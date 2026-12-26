// run.mjs: by hand
// What voice.js writes down on the graphics chip of this computer, with the real model, which it loads (some 300 MB) into the folder OUT:
//
//   OUT=/tmp/voice CHANNEL=chrome node desktop/tests/voice-chip.cjs SOUND.wav…
//
// The page gets each file for its microphone, by a stand-in for `getUserMedia` that needs no sound device; Chromium's own stand-in hangs on some Macs. It prints when each text was shown, in seconds after the page heard the first of the sound, and how long
// the last words took after the press that ends it. SOFT=1 lets the processor play the chip, which takes minutes.
const {chromium}=require('playwright'),fs=require('fs'),http=require('http'),path=require('path');
const {OUT='/tmp/voice',CHANNEL,SOFT}=process.env,page=path.join(__dirname,'../../cmd/cosmic/static/desktop'),TAIL=0.5;
const seconds=file=>{const all=fs.readFileSync(file),at=all.indexOf('data');return (all.length-at-8)/all.readUInt32LE(28);};
// The port stays the same, as the browser keeps the model for one address.
const MICROPHONE={content:`const Real=AudioContext;let play;self.AudioContext=class extends Real{constructor(how){super({...how,sinkId:{type:'none'}})}createMediaStreamSource(stream){play?.();return super.createMediaStreamSource(stream)}};
 if(navigator.mediaDevices)navigator.mediaDevices.getUserMedia=async()=>{const context=new AudioContext(),to=context.createMediaStreamDestination(),from=context.createBufferSource();from.buffer=await context.decodeAudioData(await(await fetch('/sound')).arrayBuffer());from.connect(to);play=()=>from.start();return to.stream;};`};
let now;
(async()=>{
 const server=http.createServer((q,r)=>{const name=path.basename(q.url);if(name==='sound')return fs.createReadStream(now).pipe(r);if(!/^voice[\w-]*\.js$/.test(name))return r.writeHead(200,{'content-type':'text/html'}).end('<!doctype html>');
  let text=fs.readFileSync(path.join(page,name),'utf8');if(SOFT)text=text.replace('adapter.info?.isFallbackAdapter','false');r.writeHead(200,{'content-type':'text/javascript'}).end(text);}).listen(47613,'127.0.0.1');
 await new Promise(done=>server.on('listening',done));
 for(const file of process.argv.slice(2)){now=file;
  const ctx=await chromium.launchPersistentContext(OUT+'/profile',{channel:CHANNEL,args:['--autoplay-policy=no-user-gesture-required',...(SOFT?['--enable-unsafe-webgpu','--use-webgpu-adapter=swiftshader']:[])]});await ctx.addInitScript(MICROPHONE);
  const p=await ctx.newPage();p.on('pageerror',error=>console.log('error',error.message));await p.goto(`http://localhost:${server.address().port}/`);
  const got=await p.evaluate(async secs=>{
   const {Recognition,load,missing}=await import('/voice.js'),left=await missing();if(left===null)return {why:'no graphics chip'};
   let began=performance.now();await load(()=>{});const loaded=performance.now()-began,shown=[],one=new Recognition();let from,ended,why=null;
   const now=()=>+((performance.now()-(ended??from))/1000).toFixed(2);
   await new Promise(done=>{one.onresult=({results})=>shown.push([ended?`end+${now()}`:now(),results.map(([{transcript}])=>transcript).join(' ')]);one.onerror=({error})=>{why=error;};one.onend=done;one.start();
    const looks=setInterval(()=>{if(!from&&one.size){from=performance.now()-one.size/16;}if(from&&!ended&&performance.now()-from>=secs*1000){clearInterval(looks);ended=performance.now();one.stop();setTimeout(()=>{why??='no end after 60 s';done();},60_000);}},10);});
   return {left,loaded:Math.round(loaded),why,shown};
  },seconds(file)+TAIL);
  console.log(`== ${path.basename(file)}, ${seconds(file).toFixed(1)} s; ${got.left??''} bytes were missing, ready in ${got.loaded} ms${got.why?'; '+got.why:''}`);for(const [at,text] of got.shown??[])console.log(`${at}\t${text}`);
  await ctx.close();
 }
 server.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
