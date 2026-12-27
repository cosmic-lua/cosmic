// run.mjs: no test
// The agent at the desktop, with a model that is played: each prompt `N` runs the snippet SNIPPETS[N], and its output is
// what the next request holds. With LIVE=model the prompts of the command line go to that model instead.
const L=require('./lib.cjs'),fs=require('fs'),{execFile}=require('child_process'),assert=require('assert');
const sse=(...parts)=>parts.map(x=>'data: '+JSON.stringify({id:'g',model:'x/y',choices:[x]})+'\n\n').join('')+'data: [DONE]\n\n';
const cors={'access-control-allow-origin':'*','access-control-allow-headers':'*'};
/** The windows as an agent's program reads and writes them, by their files, for the snippets of the tests. */
exports.WINDOWS=`local Files = require("cosmic.fs")
local Shape = require("cosmic.shape")
local record Row
  window: string
  kind: string
  title: string
  open: boolean
  front?: boolean
  yours?: boolean
  here?: boolean
  x?: integer
  y?: integer
  width?: integer
  height?: integer
end
local function rows(): mut {Row}
  local all: mut {Row} = {}
  for _, id in ipairs(Files.list("/dev/windows")!) do
    local one = Shape.record_of("Row"):decode_into(Files.read("/dev/windows/" .. id .. "/ctl")!)!
    if one.open then all[#all + 1] = one end
  end
  return all
end
local function front(): Row
  for _, w in ipairs(rows()) do if w.front == true then return w end end
  error("no window is in front")
end
local Host = require("cosmic.agent.host")
local function ctl(id: string, line: string) Host.write("/dev/windows/" .. id .. "/ctl", line) end
local function body(id: string): string return Files.read("/dev/windows/" .. id .. "/body")! end
`;
exports.start=async(dir,opt)=>{
 fs.rmSync(dir,{recursive:true,force:true});
 const t=await L.open(dir,{viewport:{width:1360,height:860},...opt}),snippets=[],said=[],reached=[];let system='';const play={reply:'done',wait:0,judged:[],judge:null};
 await t.ctx.route(u=>!/^(localhost|127\.0\.0\.1)$/.test(u.hostname),async r=>{
  const q=r.request(),u=new URL(q.url());
  if(q.method()==='OPTIONS')return r.fulfill({status:204,headers:cors});
  if(u.hostname!=='openrouter.ai'){reached.push(u.href);return r.fulfill({status:200,headers:cors,body:'public '+u.href});}
  if(process.env.LIVE){
   const args=['-sS','-X',q.method(),q.url(),'-H','authorization: '+(q.headers().authorization??''),'-H','content-type: application/json','--data-binary','@-'];
   const a=Date.now(),body=await new Promise(done=>{const c=execFile('curl',['--max-time','90',...args],{maxBuffer:1<<26},(e,out)=>done(out||String(e)));c.stdin.end(q.postData()??'');});
   console.log('model',Date.now()-a,'ms',body.length);
   if(/completions/.test(u.pathname))fs.appendFileSync(require('./lib.cjs').dir+'/live.log',(q.postData()??'')+'\n==>\n'+body+'\n\n');
   return r.fulfill({status:200,headers:{...cors,'content-type':/^\s*[{[]/.test(body)?'application/json':'text/event-stream'},body});
  }
  // The list of models, which is asked for with no key.
  if(u.pathname==='/api/v1/models')return r.fulfill({status:200,headers:{...cors,'content-type':'application/json'},body:'{"data":[]}'});
  assert(q.headers().authorization==='Bearer sk-or-v1-0123456789abcdef');
  if(!/completions/.test(u.pathname))return r.fulfill({status:200,headers:{...cors,'content-type':'application/json'},body:'{"data":{"id":"x/y","endpoints":[{"context_length":200000}]}}'});
  const m=JSON.parse(q.postData()).messages;let last=m.at(-1);const told=typeof m[0].content==='string'?m[0].content:m[0].content.map(c=>c.text).join('');
  // The judge of auto mode, which leaves all to the person unless a test says else.
  if(told.startsWith('You decide whether an act')){
   const record=(typeof last.content==='string'?last.content:last.content.map(c=>c.text).join('')).split('\n').map(line=>JSON.parse(line));play.judged.push(record);
   return r.fulfill({status:200,headers:{...cors,'content-type':'text/event-stream'},body:sse({delta:{role:'assistant',content:JSON.stringify(await play.judge?.(record)??{why:'JUDGE',answer:'ask'})}},{delta:{},finish_reason:'stop'})});
  }
  system=told;
  play.messages=m;if(last.role==='user')play.heard=typeof last.content==='string'?last.content:last.content.map(c=>c.text).join('');
  // What a result shows goes in a message after it.
  if(last.role==='user'&&m.at(-2)?.role==='tool'&&Array.isArray(last.content)&&last.content.some(c=>c.image_url)){play.shown=last.content.filter(c=>c.image_url).map(c=>c.image_url.url);last=m.at(-2);}
  // Its snippet is taken before the wait: a request that was stopped takes none from a later one.
  const code=last.role==='tool'?null:play.by?.(typeof last.content==='string'?last.content:last.content.map(c=>c.text).join(''))??snippets.shift()??'print("none")';
  if(play.wait)await new Promise(done=>setTimeout(done,play.wait));
  if(last.role==='tool'){said.push(typeof last.content==='string'?last.content:last.content.map(c=>c.text).join(''));return r.fulfill({status:200,headers:{...cors,'content-type':'text/event-stream'},body:sse({delta:{role:'assistant',content:play.reply}},{delta:{},finish_reason:'stop'})});}
  return r.fulfill({status:200,headers:{...cors,'content-type':'text/event-stream'},body:sse({delta:{role:'assistant',tool_calls:[{index:0,id:'c'+Date.now(),type:'function',function:{name:'run',arguments:JSON.stringify({...(play.title?{title:play.title}:{}),code})}}]}},{delta:{},finish_reason:'tool_calls'})});
 });
 // The person's terminal is the first; the agent's own comes after it.
 t.type=async l=>{await t.p.locator('.term').first().locator('.live .entry').fill(l);await t.p.keyboard.press('Enter');};
 await t.idle();await t.p.waitForTimeout(3000);await t.idle();
 await t.type('cosmic agent key openrouter');await t.p.waitForTimeout(200);await t.type('sk-or-v1-0123456789abcdef');await t.idle();
 const ask=()=>t.p.evaluate(()=>document.getElementById('ask')?.hidden??true?null:document.querySelector('#ask .text').textContent);
 /** Runs `code` as the agent; answers the questions with `yes` in turn. */
 const run=async(code,yes=[])=>{
  snippets.push(code);const n=said.length,asked=[];
  await t.type('cosmic agent ask --model x/y go');
  const late=Date.now()+45000;
  while(said.length===n){if(Date.now()>late)throw new Error('no answer to '+code);await t.p.waitForTimeout(100);const q=await ask();if(q&&await t.p.locator('#ask .yes[aria-disabled=false]').count()){asked.push(q);await t.p.click(yes.shift()?'#ask .yes':'#ask .no');}}
  await t.idle();return {said:said.at(-1),asked};
 };
 return {...t,run,ask,play,system:()=>system,said,reached,snippets};
};
