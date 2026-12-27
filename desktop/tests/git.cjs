// From a clone to a pull request in the tab, against the stand-in for GitHub of github.tl; and the sign-in to GitHub, for whoever asks there.
// run.mjs makes the repository, WORK/hub, and starts github.tl.
const L=require('./lib.cjs'),assert=require('assert'),{execFileSync}=require('child_process');(async()=>{
 const TOKEN='ghu_0123456789abcdefghij',DIR=L.dir+'/git';require('fs').rmSync(DIR,{recursive:true,force:true});
 const t=await L.open(DIR),asked=[];
 const forward=async route=>{const q=route.request(),h=q.headers(),cors={'access-control-allow-origin':'*','access-control-allow-headers':'authorization, content-type','access-control-allow-methods':'GET, POST, PATCH, DELETE'};
  if(q.method()==='OPTIONS')return route.fulfill({status:204,headers:cors});
  asked.push(`${q.method()} ${q.url()} ${h.authorization??''}`);assert(!h['x-github-api-version']);
  const a=await fetch('http://127.0.0.1:8091/',{method:'POST',body:q.postDataBuffer()??'',headers:{'x-method':q.method(),'x-url':q.url(),...(h.authorization?{'x-token':h.authorization}:{})}});
  return route.fulfill({status:a.status,headers:cors,body:Buffer.from(await a.arrayBuffer())});};
 for(const host of ['api.github.com','raw.githubusercontent.com'])await t.ctx.route(`https://${host}/**`,forward);
 // The sign-in: the person enters the code after the first look, and the token that comes then ends too soon to be used.
 const signs=[];let looks=0;
 await t.ctx.route('https://cosmic-sign-in.cosmic-as.workers.dev/**',async route=>{const q=route.request(),cors={'access-control-allow-origin':'*','access-control-allow-headers':'content-type, user-agent'};
  if(q.method()==='OPTIONS')return route.fulfill({status:204,headers:cors});
  const said=JSON.parse(q.postData()),what=new URL(q.url()).pathname;signs.push(said.grant_type?.split(':').at(-1)??what);
  const answer=what==='/login/device/code'?{device_code:'dc1',user_code:'WDJB-MJHT',verification_uri:'https://github.com/login/device',interval:1}:said.refresh_token?{access_token:TOKEN,refresh_token:'ghr_2',expires_in:28800}:looks++?{access_token:'ghu_of_the_code',refresh_token:'ghr_1',expires_in:60}:{error:'authorization_pending'};
  if(said.refresh_token)assert.equal(said.refresh_token,'ghr_1');
  return route.fulfill({status:200,headers:cors,contentType:'application/json',body:JSON.stringify(answer)});});
 const has=async(line,...parts)=>{const said=await t.run(line);for(const part of parts)assert(said.includes(part),`${line}: no ${part}`);return said;};
 await t.idle();
 // A clone goes to two hosts, and the first of them is asked for as any program's is.
 await t.type('git clone https://github.com/owner/repo');await t.p.waitForSelector('#ask:not([hidden]) .no[aria-disabled=false]');assert.match(await t.p.innerText('#ask .text'),/a program, “cosmic git clone.*connect to api\.github\.com\?/);
 assert.equal(asked.length,0);await t.p.click('#ask .no');await t.idle();assert.match(await t.text(),/did not let a program/);
 await t.lets('api.github.com','raw.githubusercontent.com');
 await has('git clone https://github.com/owner/repo','into repo, with its newest commit only');
 assert(asked.every(line=>line.endsWith(' ')),'no token yet');
 await has('cd repo; git status; ls -a','on branch main, level with origin/main','nothing changed','run.sh');
 // A link stays one from program to program, and leads to its file.
 await has('cat link.tl','print("hi")');await has('ls -l link.tl','link.tl -> hi.tl');await has('git status','nothing changed');
 // One that a program makes is one for the next.
 await t.run('ln -s run.sh made.sh');await has('git status','made.sh');await has('./made.sh','run');
 const by_page=word=>t.p.evaluate(word=>tab.kernel.write('repo/made.sh',new TextEncoder().encode(`#!/bin/sh\necho ${word}\n`)),word);
 await by_page('ran');await has('ls -l made.sh; cat run.sh','made.sh -> run.sh','echo ran');await by_page('run');await has('rm made.sh; git status','nothing changed');
 await has('git switch -c topic','on the new branch topic');
 await has('echo changed >> a.txt; mkdir -p new; echo one > new/b.txt; git status','changed    a.txt','new/b.txt');
 await has('git diff','+changed');
 await has('git add . && git commit -m "Change it"','no author identity');
 await has('git config --global user.name "Ann Öberg"; git config --global user.email ann@example.com; git commit -m "Change it"','committed');
 await has('git push','cosmic agent key github');
 await t.type('cosmic agent key github');await t.p.waitForFunction(()=>/Enter the code WDJB-MJHT at https:\/\/github\.com\/login\/device/.test([...document.querySelectorAll('.term')].at(-1).innerText));
 await t.idle();assert(/Signed in, kept in this browser.*github\.com\/apps\//s.test(await t.text())&&!/gh[ur]_/.test(await t.text()));assert.deepEqual(signs,['/login/device/code','device_code','device_code']);
 await has('git pr','https://github.com/owner/repo/pull/');
 assert.deepEqual(signs.slice(3),['refresh_token'],'one new token for all that a push asks');
 await has('git status','level with origin/topic');
 const git=(...a)=>execFileSync('git',['-C',L.dir+'/hub',...a],{encoding:'utf8'});
 assert.equal(git('log','-1','--format=%an|%s','topic').trim(),'Ann Öberg|Change it');
 assert.equal(git('diff','--stat','main','topic').trim().split('\n').length,3,'the two files alone');
 git('fsck','--strict');
 // A program holds a word in place of the token, which works for it, and for one that an agent started, as for the person.
 const seen=await has('cosmic -e \'print(require("cosmic.env").get("GITHUB_TOKEN"))\'','github-token-kept-by-this-tab');assert(!/gh[ur]_/.test(seen));
 for(const how of [{},{inside:true,guarded:true,typed:true}]){const said=await t.p.evaluate(async how=>{let text='';const one=tab.kernel.start(['git','push'],{...how,env:{PWD:'/home/tab/repo'},out:bytes=>{text+=new TextDecoder().decode(bytes);}});return `${await one.done} ${text}`;},how);assert(said.startsWith('0 '),said);}
 // What the tab cannot keep fails the program that wrote it.
 await has('cosmic -e \'assert(require("cosmic.fs").write("big", ("x"):rep(65 << 20)))\'; echo "status $?"','big was not kept','status 5');
 // The agent's own program pushes by the git of its terminal.
 assert.match(await t.p.evaluate(async()=>{let text='';const one=tab.kernel.start(['-e','print(require("cosmic.env").get("GITHUB_TOKEN"))'],{guarded:true,env:{GITHUB_TOKEN:'github-token-kept-by-this-tab'},out:bytes=>{text+=new TextDecoder().decode(bytes);}});await one.done;return text;}),/^nil$/m);
 // Any request to the API takes it, whoever sends it.
 for(const [method,path,by] of [['GET','/user',{}],['DELETE','/repos/owner/repo/git/refs/heads/x',{inside:true,agent:{}}]]){
  await t.p.evaluate(([method,path,by])=>new Promise(done=>tab.kernel.fetched({host:'api.github.com',port:443,...by},{method,path,headers:[['authorization','token github-token-kept-by-this-tab']]},undefined,m=>{if(m.why||m.end)done();},new AbortController().signal)),[method,path,by]);
  assert.equal(asked.at(-1),`${method} https://api.github.com${path} token ${TOKEN}`);}
 // It follows GitHub where a repository has a new name, a request that changes something too; another host is asked about, and sent no such request again.
 const led=await t.p.evaluate(async()=>{const real=window.fetch,calls=[],said=[],questions=[];window.fetch=async(url,how)=>{calls.push(`${how.method} ${new URL(url).host} ${how.redirect} ${how.body?.length} ${how.headers.get('authorization').slice(0,10)}`);return how.redirect==='manual'?{type:'opaqueredirect'}:new Response('ok');};
  try{for(const host of ['api.github.com','leads.example'])await new Promise(done=>tab.kernel.fetched({host,port:443,leads:async()=>{questions.push(host);}},{method:'POST',path:'/repos/old/name/git/refs',headers:[['authorization',host==='api.github.com'?'Bearer github-token-kept-by-this-tab':'Bearer other']]},new Uint8Array(3),m=>{if(m.why||m.end){said.push(m.why??'answered');done();}},new AbortController().signal));}finally{window.fetch=real;}return {calls,said,questions};});
 assert.deepEqual(led.calls,['POST api.github.com follow 3 Bearer ghu','POST leads.example manual 3 Bearer oth']);assert.deepEqual(led.questions,[]);assert(led.said[0]==='answered'&&/name the address/.test(led.said[1]),led.said);
 // It goes nowhere else.
 const before=asked.length;
 const held=await t.p.evaluate(async()=>{const out=[],ask=(host,method,path)=>new Promise(done=>tab.kernel.fetched({host,port:443,agent:false},{method,path,headers:[['authorization','Bearer github-token-kept-by-this-tab']]},new Uint8Array(),m=>{if(m.why||m.end)done(m.why??'answered');},new AbortController().signal));
  for(const one of [['api.github.example','GET','/repos/owner/repo'],['raw.githubusercontent.com','GET','/owner/repo/main/a.txt']])out.push(one.join(' ')+': '+await ask(...one));return out;});
 for(const line of held)assert(line.includes('goes to api.github.com alone'),line);
 assert.equal(asked.length,before);
 // After a reload the repository is as it was.
 await t.p.reload();await t.idle();await has('cd repo; git log --oneline; git status','Change it','nothing changed');
 assert(asked.filter(line=>line.includes('raw.')).every(line=>line.endsWith(' ')),'the token goes to the API alone');
 const child=['cosmic','-e','print(require("cosmic.env").get("GITHUB_TOKEN"))'].map(word=>`'${word}'`).join(' ');
 await has('cosmic agent key github --clear','Forgotten');assert.match(await t.run(child),/^nil$/m,'nor does a shell that had the word give it on');
 console.log('PASS');await t.ctx.close();})().catch(e=>{console.log(e);process.exit(1)});
