// run.mjs: by hand
// The time to the first prompt: a new browser each time, then the page again, at a slow and at a fast line.
const {chromium}=require('playwright'),fs=require('fs');(async()=>{const url=process.argv[2]??'http://localhost:8092/',out={};
for(const [name,mbit] of [['fast',0],['10Mbit',10]]){const first=[],again=[];for(let i=0;i<(mbit?3:7);i++){const d=require('./lib.cjs').dir+'/first-'+i;fs.rmSync(d,{recursive:true,force:true});const c=await chromium.launchPersistentContext(d,{viewport:{width:1200,height:760}}),p=c.pages()[0],s=await c.newCDPSession(p);
if(mbit){await s.send('Network.enable');await s.send('Network.emulateNetworkConditions',{offline:false,latency:20,downloadThroughput:mbit*125000,uploadThroughput:mbit*125000})}
const time=async go=>{const t=Date.now();await go();await p.waitForFunction(()=>/\$/.test(document.querySelector('.term .live')?.textContent??''),null,{timeout:60000,polling:20});return Date.now()-t};
first.push(await time(()=>p.goto(url)));await p.waitForTimeout(600);again.push(await time(()=>p.reload()));await c.close().catch(()=>{});}
const mid=a=>a.sort((x,y)=>x-y)[a.length>>1];out[name]={first:mid(first),again:mid(again)}}
console.log(JSON.stringify(out))})().catch(e=>{console.log(e.message);process.exit(1)})
