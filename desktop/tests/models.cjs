// The list of models in the bar of a chat, `cosmic agent model` in a terminal, and who answers then. Needs `node desktop/serve.mjs`.
const L=require('./lib.cjs'),{start}=require('./agent.cjs');
(async()=>{
  const t=await start(L.dir+'/models'),{p,ctx,snippets}=t,asked=[];let n=0,lists=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  await ctx.route(u=>u.hostname==='openrouter.ai',r=>{
    const q=r.request(),u=new URL(q.url());
    if(q.method()==='GET'&&u.pathname==='/api/v1/models'){lists++;return r.fulfill({status:200,headers:{'access-control-allow-origin':'*','content-type':'application/json'},body:JSON.stringify({data:['one/big','two/small','two/small:batch','three/other'].map(id=>({id}))})});}
    if(q.method()==='POST')asked.push(JSON.parse(q.postData()).model);
    return r.fallback();
  });
  const wait=ms=>p.waitForTimeout(ms),until=async f=>{for(let i=0;i<150;i++){if(await f())return true;await wait(100);}return false;};
  const chat=p.locator('.window:has(.told)').first(),list=chat.locator('header select.model'),names=()=>list.locator('option').allTextContents(),value=()=>list.inputValue();
  const busy=()=>p.evaluate(()=>[...document.querySelectorAll('.window:has(.told) > header > .stop')].some(x=>!x.hidden)),rest=async()=>{await wait(200);await until(async()=>!await busy());await wait(300);};
  const say=async text=>{await chat.locator('.message textarea').fill(text);await p.keyboard.press('Enter');await rest();};
  const file=()=>p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('.config/cosmic/settings')??new Uint8Array()));

  await t.type('open chat');await p.waitForSelector('.message textarea');
  ok('the list has the models of the key',await until(async()=>(await names()).length===4)&&(await names()).join()==='anthropic/claude-sonnet-5.6,one/big,two/small,three/other',await names());
  ok('it shows who would answer',await value()==='anthropic/claude-sonnet-5.6',await value());
  await say('hello');ok('who answers',asked.at(-1)==='anthropic/claude-sonnet-5.6',asked);
  await list.selectOption('two/small');await say('and now');
  ok('the one picked answers the next message',asked.at(-1)==='two/small'&&await value()==='two/small',[asked,await value()]);
  ok('in the same talk',(await chat.locator('.told .page > blockquote:has(> :not(blockquote))').allInnerTexts()).join()==='hello,and now',await chat.locator('.told').innerText());
  ok('and it is kept',await until(async()=>await file()==='agent: model two/small\n'),await file());
  // Picked while a turn runs, it is for the turn after.
  t.play.wait=900;const from=asked.length;await chat.locator('.message textarea').fill('slow');await p.keyboard.press('Enter');await wait(500);await list.selectOption('one/big');await wait(300);t.play.wait=0;await rest();
  ok('a turn ends with the model it began with',asked.slice(from).every(x=>x==='two/small'),asked.slice(from));
  await say('next');ok('and the next has the other',asked.at(-1)==='one/big',asked);
  await until(async()=>await file()==='agent: model one/big\n');
  await chat.locator('.fresh').click();await wait(500);await chat.locator('.close').click();await wait(300);await say('new');ok('a new chat goes on with it',asked.at(-1)==='one/big'&&await value()==='one/big',[asked,await value()]);
  // Picked and said at once while the program starts, twice; and what the agent left running goes on.
  await p.evaluate(()=>tab.kernel.live.forEach(x=>x.agent&&!x.inside&&x.kill()));await wait(300);const early=asked.length;
  await list.selectOption('three/other');await chat.locator('.message textarea').fill('quick');await p.keyboard.press('Enter');await chat.locator('.message textarea').fill('more');await p.keyboard.press('Enter');await rest();
  ok('a pick at the start of a program is kept',asked.length>early&&asked.slice(early).every(x=>x==='three/other')&&(await chat.locator('.told .page > blockquote:has(> :not(blockquote))').allInnerTexts()).join()==='new,quick,more',[asked.slice(early),await chat.locator('.told').innerText()]);
  const program=()=>p.evaluate(()=>{const {program}=tab.desk.windows().find(w=>w.chat&&!w.terminal).chat;program.seen??=Math.random();return program.seen;}),was=await program();
  await list.selectOption('one/big');await say('back');ok('a pick starts no other program',asked.at(-1)==='one/big'&&was===await program(),asked);
  await until(async()=>await file()==='agent: model one/big\n');await wait(300);
  // The prompt of a terminal, whose words follow what was chosen.
  const words=async text=>{await t.type(text);await wait(300);await until(()=>p.evaluate(()=>![...document.querySelectorAll('.window:has(.term) > header > .stop')].some(x=>!x.hidden)));await wait(300);};
  await words('what is in this folder?');ok('words at the prompt go to it',asked.at(-1)==='one/big',asked);
  await t.type('cosmic agent model three/other');await wait(300);await t.idle();ok('the command chooses',await until(async()=>await file()==='agent: model three/other\n'),await file());
  await words('and what else is there?');ok('and the prompt follows at once',asked.at(-1)==='three/other',asked);
  await say('mine');ok('a chat keeps its own',asked.at(-1)==='one/big',asked);
  await wait(3000);await p.reload();await p.waitForSelector('.told .page > blockquote:has(> :not(blockquote))',{timeout:30000});
  ok('a reload shows who answers there',await until(async()=>await value()==='one/big'),await value());
  await say('again');ok('who still does',asked.at(-1)==='one/big',asked);
  const read=lists;await say('once');await say('twice');ok('the list is not read for each message',lists===read,[read,lists]);
  // A key that is added while the program runs, and then the only one there is, once the program has gone.
  await ctx.route(u=>u.hostname==='api.openai.com',r=>{const q=r.request();if(q.method()==='POST')asked.push('openai '+JSON.parse(q.postData()).model);return r.fulfill({status:q.method()==='OPTIONS'?204:400,headers:{'access-control-allow-origin':'*','access-control-allow-headers':'*','content-type':'application/json'},body:q.method()==='OPTIONS'?undefined:'{"error":{"message":"not today"}}'});});
  const last=()=>asked.at(-1).split(' '),mine=async()=>(await chat.locator('.told .page > blockquote:has(> :not(blockquote))').allInnerTexts()).join();
  await t.type('cosmic agent key openai');await wait(300);await t.type('sk-proj-0123456789abcdef0123456789abcdef');await t.idle();
  ok('a new key brings its models',await until(async()=>(await names()).includes('sol')),await names());
  await list.selectOption('sol');await say('by another');ok('which answer at once',last()[0]==='openai'&&(await mine()).endsWith('twice,by another'),[asked.slice(-3),await chat.locator('.told').innerText()]);
  await list.selectOption('one/big');await say('back again');ok('and go again',asked.at(-1)==='one/big',asked.slice(-3));
  await p.evaluate(()=>tab.kernel.live.forEach(x=>x.agent&&!x.inside&&x.kill()));await t.type('cosmic agent key openrouter --clear');await wait(500);await t.idle();
  await list.selectOption('sol');const before=await mine();await say('rescued');
  ok('a pick goes on with a talk whose model has no key now',last()[0]==='openai'&&(await mine())===before+',rescued',[asked.slice(-3),await chat.locator('.told').innerText()]);
  // The other way round, and found by a page that is loaded again: a message that no model gets loses no talk.
  await t.type('cosmic agent key openrouter');await wait(300);await t.type('sk-or-v1-0123456789abcdef');await wait(300);await t.idle();await t.type('cosmic agent key openai --clear');await wait(3000);await t.idle();
  await p.reload();await chat.locator('.message textarea').waitFor({timeout:30000});await until(async()=>(await names()).includes('one/big'));await wait(1500);
  const none=asked.length;await say('stuck');ok('a model with no key is asked nothing, and the chat says why',asked.length===none&&/credential/.test(await chat.locator('.told').innerText())&&!await busy(),[asked.slice(-2),await chat.locator('.told').innerText()]);
  await list.selectOption('one/big');await say('mended');
  ok('and a pick goes on with the same talk',asked.at(-1)==='one/big'&&JSON.stringify(t.play.messages).includes('rescued'),[asked.slice(-2),await chat.locator('.told').innerText()]);
  const wide=await chat.evaluate(x=>x.querySelector('header').scrollWidth<=x.querySelector('header').clientWidth);ok('the bar holds it',wide);
  if(process.env.SHOTS)await p.screenshot({path:process.env.SHOTS+'/models.png'});
  await chat.locator('header').click({position:{x:20,y:10}});await p.setViewportSize({width:390,height:780});await wait(400);
  await list.click();await wait(200);ok('a touch of it opens no list of windows',!await p.locator('#windows, .sheet:popover-open').first().isVisible().catch(()=>false));await p.keyboard.press('Escape');
  ok('a phone shows it too',await list.isVisible()&&await chat.evaluate(x=>x.querySelector('header').scrollWidth<=x.querySelector('header').clientWidth));
  if(process.env.SHOTS)await p.screenshot({path:process.env.SHOTS+'/models-phone.png'});
  console.log(n,'checks');await ctx.close();
})().catch(e=>{console.log('ERROR',e.message);process.exit(1);});
