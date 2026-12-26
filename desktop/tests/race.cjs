const T=process.env.TREE+'/desktop',fs=require('fs'),{execSync,spawn}=require('child_process');process.env.COSMIC_DESKTOP_WORK=process.argv[2];
fs.rmSync(process.argv[2],{recursive:true,force:true});fs.mkdirSync(process.argv[2]+'/site',{recursive:true});
const L=require(T+'/tests/lib.cjs'),site=process.argv[2]+'/site',port=process.argv[3];
(async()=>{const a=execSync(`sh ${T}/publish.sh ${site}`,{encoding:'utf8'}).trim();const s=spawn('node',[T+'/serve.mjs',site+'/',port],{stdio:'ignore'});process.on('exit',()=>s.kill());
for(;;){try{await fetch(`http://127.0.0.1:${port}/`);break}catch{await new Promise(r=>setTimeout(r,50))}}
process.env.URL=`http://localhost:${port}/your/`;const t=await L.open(process.argv[2]+'/p');t.p.removeAllListeners('console');await t.idle();
for(let i=0;i<80;i++){if(await t.p.evaluate(async n=>!!await (await caches.open(n)).match('/'),'desk-'+a))break;await t.p.waitForTimeout(500)}
s.kill();const got={},end=Date.now()+Number(process.env.MS);while(Date.now()<end){await t.p.goto(`http://localhost:${port}/your/${Date.now()%2?'time-machine':'x'}`);await t.p.waitForFunction(()=>document.querySelector('.term')&&tab.front()?.idle||!gate.hidden,null,{timeout:20000}).catch(()=>{});
const r=await t.p.evaluate(()=>document.querySelector('.term')&&tab.front()?.idle?'prompt':gate.hidden?'stuck '+document.body.innerText.slice(0,200):gate.innerText.slice(0,120));got[r]=(got[r]??0)+1;}
console.log(process.env.TREE,JSON.stringify(got));await t.ctx.close();process.exit()})().catch(e=>{console.log(e);process.exit(1)});
