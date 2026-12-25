// A visitor of an address's first name, before and after it had a new one: node names.cjs OLD NEW, two folders that
// publish.sh laid out.
const L=require('./lib.cjs'),fs=require('fs'),path=require('path'),assert=require('assert'),{spawn}=require('child_process');(async()=>{
const [,,old,now]=process.argv,d='/tmp/w/d/names',at='http://localhost:8094/';fs.rmSync(d,{recursive:true,force:true});let server;
const serve=async root=>{if(server){server.kill();await new Promise(r=>server.on('exit',r))}server=spawn('node',[path.join(__dirname,'../serve.mjs'),root+'/','8094'],{stdio:'ignore'});await new Promise(r=>setTimeout(r,700))};
const visit=async name=>{process.env.URL=at+name;const t=await L.open(d);await t.idle();return t};
try{await serve(old);let t=await visit('a-database');await t.run('rm stars.csv');await t.run('echo mine > mine.txt');await t.p.waitForTimeout(1500);await t.ctx.close();
await serve(now);for(const name of ['a-database#x','your-database']){t=await visit(name);await t.p.waitForFunction(()=>document.title==='cosmic as your database');
 const says=await t.run('ls');console.log(t.p.url(),JSON.stringify(says).slice(-200));assert(t.p.url().startsWith(at+'your-database'));const text=await t.text();assert(text.includes('mine.txt'),'the files stay');assert(!/stars\.csv *(\n| {2})/.test(text.slice(text.lastIndexOf('ls'))),'a file taken away stays away');await t.ctx.close()}
t=await visit('an-agent');assert.equal(t.p.url(),at+'your-agent');await t.p.waitForTimeout(500);assert((await t.text()).includes('Someone here writes programs'));await t.p.reload();await t.idle();assert.equal(t.p.url(),at+'your-agent');await t.ctx.close();console.log('ok')}
finally{server.kill()}})().catch(e=>{console.log(e);process.exit(1)})
