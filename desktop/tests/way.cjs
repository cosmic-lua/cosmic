// Which way a host is reached, with an exit node and without: beside a tailscaled named gopeer that offers itself. AUTH is a key of that tailnet.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/way1';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();
const ways=()=>p.evaluate(async()=>{const r=[];for(const [h,a] of [['example.com',false],['example.com',true],['gopeer',true],['gopeer',false],['openrouter.ai',false],['100.64.0.1',false],['x.tailtest.ts.net',true]])r.push(await tab.kernel.route(h,a));return r.join()});
assert.equal(await ways(),'browser,browser,node,node,browser,node,node');
await t.type(`cosmic tailscale up --login-server http://127.0.0.1:8080 --control-key ${L.key()} --auth-key ${process.env.AUTH}`);await t.idle(20000);console.log(await t.who());assert.equal(await ways(),'browser,browser,node,node,browser,node,node');
assert.equal(await p.evaluate(async()=>(await tab.cosmic('secret',{name:'suffix'})).value),'tailtest.ts.net');
console.log((await t.run('cosmic tailscale up --exit-node gopeer',9000)).slice(-260));assert.equal(await ways(),'node,browser,node,node,browser,node,node');
await p.evaluate(()=>{self.ways=new Set();self.asks=setInterval(async()=>self.ways.add(await tab.kernel.route('example.com')),15)});await t.run('cosmic tailscale up --hostname other',20000);assert.equal(await p.evaluate(()=>{clearInterval(asks);return [...self.ways].join()}),'node');
await p.reload();await t.idle();for(let i=0;i<5;i++)assert.equal(await p.evaluate(()=>tab.kernel.route('example.com')),'node');await p.waitForFunction(()=>tab.cosmic('hello').then(({up})=>up),null,{timeout:40000});
await t.run('cosmic tailscale up --exit-node=',9000);assert.equal(await ways(),'browser,browser,node,node,browser,node,node');
await t.run('cosmic tailscale logout',9000);assert.equal(await p.evaluate(async()=>(await tab.cosmic('secret',{name:'suffix'})).value),'');console.log('good');await t.ctx.close()})().catch(e=>{console.log('ERR',e.message);process.exit(1)})
