// The keys of three companies: each is asked for, kept, and goes with the requests to its own company's models alone.
// Needs `node desktop/serve.mjs`; the answers are played.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');
const KEYS={openai:'sk-proj-0123456789abcdef',anthropic:'sk-ant-api03-0123456789abcdef',openrouter:'sk-or-v1-0123456789abcdef'};
const cors={'access-control-allow-origin':'*','access-control-allow-headers':'*','access-control-allow-methods':'*'};
const wire=(...events)=>events.map(e=>`event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join('');
const PLAYED={
 'api.openai.com':()=>wire({type:'response.output_item.done',output_index:0,item:{type:'message',content:[{type:'output_text',text:'by openai'}]}},{type:'response.completed',response:{status:'completed'}}),
 'api.anthropic.com':()=>wire({type:'message_start',message:{id:'m',role:'assistant',usage:{input_tokens:1}}},{type:'content_block_start',index:0,content_block:{type:'text',text:''}},{type:'content_block_delta',index:0,delta:{type:'text_delta',text:'by anthropic'}},{type:'content_block_stop',index:0},{type:'message_delta',delta:{stop_reason:'end_turn'},usage:{output_tokens:1}},{type:'message_stop'}),
 'openrouter.ai':()=>'data: '+JSON.stringify({choices:[{delta:{content:'by openrouter'},finish_reason:'stop'}]})+'\n\ndata: [DONE]\n\n',
};
(async()=>{
 fs.rmSync(L.dir+'/keys',{recursive:true,force:true});
 const t=await L.open(L.dir+'/keys'),seen=[],traded=[];
 await t.ctx.route(u=>!/^(localhost|127\.0\.0\.1)$/.test(u.hostname),async r=>{
  const q=r.request(),u=new URL(q.url());if(q.method()==='OPTIONS')return r.fulfill({status:204,headers:cors});
  if(u.pathname==='/api/v1/auth/keys'){traded.push([JSON.parse(q.postData()),q.headers().authorization]);const good=JSON.parse(q.postData()).code==='the-code';return r.fulfill({status:good?200:400,headers:{...cors,'content-type':'application/json'},body:good?JSON.stringify({key:KEYS.openrouter}):'{"error":{"message":"Invalid code"}}'});}
  const h=q.headers();const size=(q.postDataBuffer()??'').length;seen.push({host:u.hostname,path:u.pathname,key:h['x-api-key']??h.authorization,direct:h['anthropic-dangerous-direct-browser-access'],model:q.method()==='POST'?JSON.parse(q.postData()||'{}').model:null,...(size>65536?{size}:{})});
  return r.fulfill(q.method()==='POST'&&PLAYED[u.hostname]?{status:200,headers:{...cors,'content-type':'text/event-stream'},body:PLAYED[u.hostname]()}:{status:404,headers:cors,body:'{}'});
 });
 const has=(text,part)=>assert(text.includes(part),`want ${part} in: ${text}`),last=host=>seen.findLast(s=>s.host===host&&s.model);
 const keep=async(line,key)=>{const was=(await t.text()).length;await t.type(line);await t.p.waitForFunction(()=>tab.front().asking);await t.type(key);await t.idle();return (await t.text()).slice(was);};
 try{
  await t.idle();await t.p.waitForTimeout(2500);await t.idle();
  has(await t.run('cosmic agent ask hi'),'no key for a model');
  // OpenRouter gives a key for a code of its page: the chat's button begins that.
  await t.type('open chat');await t.p.locator('.told .ui-button.main').click();await t.p.waitForFunction(()=>[...tab.desk.windows()].some(w=>w.terminal?.asking));
  const page=new URL(await t.p.locator('.term a').last().getAttribute('href'));assert(page.origin+page.pathname==='https://openrouter.ai/auth'&&page.searchParams.get('code_challenge_method')==='S256');
  await t.type('OTHER_KEY=abc');await t.idle();assert.equal(traded.length,0);has(await t.text(),'neither a code nor a key');
  has(await keep('cosmic agent key openrouter','bad-code'),'Invalid code');assert.match(await t.run('cosmic agent key'),/openrouter: none/);
  has(await keep('cosmic agent key openrouter','the-code'),'It is sent only to openrouter');assert.equal(traded.at(-1)[1],undefined);
  const made=new URL(await t.p.locator('.term a').last().getAttribute('href')).searchParams.get('code_challenge'),hash=require('crypto').createHash('sha256').update(traded.at(-1)[0].code_verifier).digest('base64url');assert.equal(made,hash);
  assert.match(await t.run('cosmic agent key'),/openrouter: kept in this browser/);assert(!(await t.text()).includes(KEYS.openrouter));await t.run('cosmic agent key openrouter --clear');
  await t.p.evaluate(()=>tab.desk.windows().find(w=>w.key==='chat').shut());
  has(await keep('cosmic agent key openai',KEYS.anthropic),'a key of openai begins with sk-; nothing is kept');
  has(await keep('cosmic agent key openai',KEYS.openai),'It is sent only to openai');
  let said=await t.run('cosmic agent ask hi');has(said,'by openai');has(said,'gpt-6.2-sol answers, by openai');
  assert.deepEqual(last('api.openai.com'),{host:'api.openai.com',path:'/v1/responses',key:'Bearer '+KEYS.openai,direct:undefined,model:'gpt-6.2-sol'});
  has(await keep('cosmic agent key openrouter',KEYS.openrouter),'It is sent only to openrouter');has(await keep('cosmic agent key anthropic',KEYS.anthropic),'It is sent only to anthropic');
  said=await t.run('cosmic agent key');for(const id in KEYS)has(said,id+': kept in this browser');
  said=await t.run('cosmic agent ask hi');has(said,'by anthropic');has(said,'claude-opus-5-6 answers, by anthropic');
  assert.deepEqual(last('api.anthropic.com'),{host:'api.anthropic.com',path:'/v1/messages',key:KEYS.anthropic,direct:'true',model:'claude-opus-5-6'});
  has(await t.run('cosmic agent ask --model luna hi'),'by openai');assert.equal(last('api.openai.com').model,'gpt-6-luna');
  has(await t.run('cosmic agent ask --model x/y hi'),'by openrouter');assert.equal(last('openrouter.ai').key,'Bearer '+KEYS.openrouter);
  // A request of more than 64 KB goes too: a long conversation is one.
  await t.p.evaluate(()=>tab.kernel.write('long.txt',new TextEncoder().encode('a long tale '.repeat(9000))));
  has(await t.run('cosmic agent ask --model x/y - < long.txt'),'by openrouter');assert(last('openrouter.ai').size>108000);
  // No program sees a key, and none has one sent to another host or another path.
  said=await t.run(`cosmic -e 'local Env = require("cosmic.env"); for _, n in ipairs({"ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OPENROUTER_API_KEY"}) do print(Env.get(n)) end'`);
  for(const key of Object.values(KEYS))assert(!said.includes(key),said);
  const n=seen.length;
  for(const [host,name,value] of [['https://evil.example/','authorization','Bearer sk-kept-by-this-tab'],['https://api.openai.com/v1/files','authorization','Bearer sk-kept-by-this-tab'],['https://api.anthropic.com/v1/files','x-api-key','sk-ant-kept-by-this-tab'],['https://api.openai.com/v1/models','x-api-key','sk-ant-kept-by-this-tab'],['https://openrouter.ai/api/v1/keys','authorization','Bearer sk-or-v1-kept-by-this-tab']])
   assert.match(await t.p.evaluate(async([to,name,value])=>{
    const url=new URL(to);
    return new Promise(end=>tab.kernel.fetched({host:url.hostname,port:443},{method:'GET',path:url.pathname,headers:[[name,value]]},null,got=>end(got.why??'sent'),new AbortController().signal));
  },[host,name,value]),/goes to the models of .* alone/);
  // What an agent starts spends no key, also where the person lets it reach the company.
  assert.match(await t.p.evaluate(()=>new Promise(end=>tab.kernel.fetched({host:'api.openai.com',port:443,inside:true},{method:'GET',path:'/v1/models',headers:[['authorization','Bearer sk-kept-by-this-tab']]},null,got=>end(got.why??'sent'),new AbortController().signal))),/cannot use the OpenAI key/);
  assert.equal(seen.length,n);
  await t.run('cosmic agent key anthropic --clear');has(await t.run('cosmic agent ask hi'),'by openai');
  console.log('all passed');
 }catch(e){console.log('FAILED',e.message);process.exitCode=1;}
 await t.p.screenshot({path:L.dir+'/keys.png'});await t.ctx.close();
})();
