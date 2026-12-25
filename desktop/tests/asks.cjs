// Questions of the agent with buttons and fields, and pages that follow a file or a site. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs');
const D='local d = require("mcp.desktop")\n';
(async()=>{
  const phone=!!process.env.PHONE,t=await start(process.env.PROF||require('./lib.cjs').dir+'/asks'+(phone?'-phone':''),phone?{viewport:{width:402,height:812},isMobile:true,hasTouch:true}:{}),{p,ctx,play,snippets,said,reached}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const all=sel=>p.locator(sel).allInnerTexts(),wait=ms=>p.waitForTimeout(ms),last=()=>said.at(-1);
  const busy=()=>p.evaluate(()=>[...document.querySelectorAll('.say .stop')].some(b=>!b.hidden)),rest=async()=>{await wait(200);for(let i=0;await busy();i++){if(i>250)throw new Error('still busy');await wait(100);}await wait(150);};
  const say=async(text,code)=>{if(code)snippets.push(D+code);if(phone)await p.evaluate(()=>tab.open('chat'));await p.locator('.say textarea').first().fill(text);await p.keyboard.press('Enter');await wait(100);};
  const mine=async()=>(await all('.talk .mine')).at(-1);
  const inner=async sel=>{for(let i=0;i<60;i++){for(const f of p.frames())try{if(await f.locator(sel).count())return f;}catch{}await wait(100);}throw new Error('no frame has '+sel);};
  const shows=async(f,sel,want,ms=8000)=>{for(const end=Date.now()+ms;Date.now()<end;await wait(100))if(want.test(await f.locator(sel).textContent()))return true;return false;};
  await t.type('open chat');await p.waitForSelector('.say textarea');await wait(2000);

  await say('choose','print(d.ask({text="Which color?", choices={"Amber", "Deep blue"}}).next)');await rest();
  ok('asks and goes on',/End your turn now/.test(last()),last());
  ok('two buttons',(await all('.asks button')).join()==='Amber,Deep blue',await all('.asks button'));
  ok('it is seen that the agent asks',await p.evaluate(()=>tab.desk.agents({}).find(a=>/^Chat/.test(a.title)).state)==='asks');
  if(process.env.SHOTS)await p.screenshot({path:process.env.SHOTS+'/ask.png'});
  // The page goes, and comes back.
  await wait(500);await p.reload();await p.waitForSelector('.asks button',{timeout:40000}).catch(()=>{});ok('the question is there after a reload',(await all('.asks button')).join()==='Amber,Deep blue',await all('.talk'));
  await p.evaluate(()=>document.querySelector('.asks button').click());ok('no script presses',await p.locator('.asks').count()===1);
  await wait(800);snippets.push('print("heard")');await p.locator('.asks button').nth(1).click();await rest();
  ok('the answer is my message',await mine()==='Deep blue'&&/heard/.test(last()),[await mine(),last()]);
  ok('the buttons go, the words stay',await p.locator('.asks').count()===0&&(await all('.talk .theirs')).includes('Which color?'),await all('.talk .theirs'));
  await say('form','d.ask({text="A table for the evening", choices={"Book it", "Cancel"}, fields={{name="Name", value="Will"}, {name="Guests", kind="number", value="2"}, {name="Where", options={"Inside", "Garden"}, value="Garden"}, {name="Notes", kind="long"}, {name="Quiet", kind="yes", value="yes"}}})');await rest();
  if(process.env.SHOTS)await p.screenshot({path:process.env.SHOTS+'/form.png'});
  await wait(700);await p.locator('.asks input').first().press('Enter');await wait(200);ok('Enter in a field picks nothing',await p.locator('.asks').count()===1);
  await p.locator('.asks textarea').fill('By the window');await p.locator('.asks input[type=number]').fill('3');snippets.push('print("got")');await p.locator('.asks button').first().click();await rest();
  ok('a form comes as lines',await mine()==='Book it\nName: Will\nGuests: 3\nWhere: Garden\nNotes: By the window\nQuiet: yes',await mine());
  await say('again','d.ask({text="One?", choices={"a"}})\nd.ask({text="Two?", choices={"b"}})');await rest();ok('one question at a time',(await all('.asks button')).join()==='b');
  await say('words','print(1)');await rest();ok('words answer it too',await p.locator('.asks').count()===0);
  await say('odd','for _, q in ipairs({{text="x"}, {text="x", choices={"a", "a"}}, {text="x", fields={{name="API key"}}}, {text="x", fields={{name="n", kind="file"}}}}) do print(pcall(d.ask, q)) end');await rest();
  ok('what is no question is refused',/as your answer/.test(last())&&/same name/.test(last())&&/a key or a password/.test(last())&&/one of text/.test(last()),last());

  // A page follows a file and a site.
  const page='<title>Live</title><p id=file></p><p id=site></p><p id=gone></p><p id=no></p><script>const show = node => (text, {error}) => node.textContent = text ?? \'! \' + error; self.stop = cosmic.live(\'notes.csv\', show(file)); cosmic.live(\'nothing.txt\', show(gone)); cosmic.live(\'.hidden\', show(no)); cosmic.live(\'https://data.example/a?b=1\', show(site), {every: 5})</script>';
  const html=JSON.stringify(page);
  await say('live',`assert(require("cosmic.fs").write("notes.csv", "one") and require("cosmic.fs").write(".hidden", "h"))\nd.draw({title="Live", app=true, html=${html}})`);
  await p.waitForSelector('#ask:not([hidden]) .yes[aria-disabled=false]',{timeout:15000});ok('a site is asked for',/Let the page “Live” connect to data.example\?/.test(await t.ask()),await t.ask());const before=reached.length;ok('and not read before',!reached.some(x=>/data.example/.test(x)));
  await p.click('#ask .yes');await rest();let f=await inner('#site');
  ok('it shows the file',await shows(f,'#file',/^one$/),await f.locator('#file').textContent());ok('and the site',await shows(f,'#site',/^public https:\/\/data\.example\/a\?b=1$/),await f.locator('#site').textContent());
  ok('a file that is not there is told',await shows(f,'#gone',/^! there is no file/));ok('and one with a dot is shown',await shows(f,'#no',/^h$/));
  await say('change','assert(require("cosmic.fs").write("notes.csv", "two"))');await rest();ok('a change of the file shows',await shows(f,'#file',/^two$/),await f.locator('#file').textContent());
  await wait(6500);ok('the site is read again',reached.filter(x=>/data.example/.test(x)).length>=2,reached);
  await p.evaluate(()=>tab.kernel.saving);await wait(6000);await p.reload();await p.waitForSelector('.apps iframe',{timeout:40000});f=await inner('#site');
  ok('an app keeps the yes',await shows(f,'#site',/^public/,15000)&&!await t.ask(),[await f.locator('#site').textContent(),await t.ask()]);
  await f.evaluate(()=>stop());await p.evaluate(()=>tab.kernel.write('notes.csv',new TextEncoder().encode('three')));await wait(800);ok('it can stop',await f.locator('#file').textContent()==='two');
  // A drawing that is told no reads nothing.
  await say('other','d.draw({title="Other", html="<p id=o></p><script>cosmic.live(\'https://other.example/\', (text, {error}) => o.textContent = text ?? error)</script>"})');await p.waitForSelector('#ask:not([hidden]) .no[aria-disabled=false]',{timeout:15000});await p.click('#ask .no');await rest();f=await inner('#o');
  ok('a no is a no',await shows(f,'#o',/did not let the page “Other” connect/)&&!reached.some(x=>/other.example/.test(x)),reached);
  // A yes is for the host, whichever page or agent asks next, until the person takes it back.
  const shows_b=async(name,to)=>{await say(name,`d.draw({title="Swap", html="<p id=${name}></p><script>cosmic.live(\'https://swap.example/${to}\', (text, {error}) => ${name}.textContent = text ?? error)</script>"})`);};
  const asked=()=>p.waitForSelector('#ask:not([hidden]) .yes[aria-disabled=false]',{timeout:15000}).then(()=>t.ask(),()=>null);
  await shows_b('first','a');ok('a new host is asked for',/connect to swap.example/.test(await asked()??''),await t.ask());await p.click('#ask .yes');await rest();
  await shows_b('second','b');await rest();ok('and no page asks for it again',await shows(await inner('#second'),'#second',/^public/)&&!await t.ask(),[await t.ask(),reached]);
  await say('agent','print(d.shell({line="cosmic fetch https://swap.example/c"}).output)');await rest();ok('nor does an agent',reached.some(x=>/swap.example\/c/.test(x))&&!await t.ask(),[await t.ask(),reached]);
  await p.evaluate(()=>{for(const w of tab.desk.windows())if(w.agent&&w.terminal)w.node.querySelector('.close').click();tab.open('terminal')});await t.type('cosmic hosts');await t.idle();ok('the person sees the list',/data\.example\nswap\.example/.test(await t.text()),await t.text());await t.type('cosmic hosts forget');await t.idle();ok('and takes it back',/for each host again/.test(await t.text()));if(phone)await p.evaluate(()=>tab.open('chat'));
  await shows_b('third','d');ok('then each is asked for anew',/connect to swap.example/.test(await asked()??'')&&!reached.some(x=>/swap.example\/d/.test(x)),[await t.ask(),reached]);
  await say('fourth','d.draw({title="Swap", html="<p id=s3>none</p>"})');await p.evaluate(()=>{for(const w of tab.desk.windows())if(w.name==='Swap')w.node.querySelector('.close').click()});await rest();await wait(500);ok('and its question goes with its window',!await t.ask()&&!reached.some(x=>/swap.example\/d/.test(x)),[await t.ask(),reached]);
  await say('nag','d.draw({title="Nag", html="<p id=g></p><script>let n = 0; const go = () => { n++; if (n < 12) cosmic.live(`https://n${n}.example/`, (text, {error}) => { g.textContent = n + error; go(); }); }; go()</script>"})');
  let noes=0;for(;noes<10;noes++){if(!await p.waitForSelector('#ask:not([hidden]) .no[aria-disabled=false]',{timeout:4000}).catch(()=>null))break;await p.click('#ask .no');}ok('eight noes are enough',noes===8,noes);await rest();
  await say('key','d.ask({text="Which one?", fields={{name="Value"}}})');await rest();await p.evaluate(()=>tab.open('chat'));await wait(700);await p.locator('.asks input').fill('ghp_'+'a1B2'.repeat(9));await p.locator('.asks button').first().click();await wait(400);
  ok('a key is not sent',await p.locator('.asks .bad').count()===1&&!/ghp_/.test(await mine()),await mine());
  // A yes that comes after the page let go of the site reads nothing.
  await p.evaluate(()=>[...document.querySelectorAll('.apps .close')].forEach(x=>x.click()));await p.evaluate(()=>tab.open('terminal'));if(phone)await p.evaluate(()=>tab.open('chat'));
  await say('made',`d.draw({title="Late", html="<p id=site2></p><script>const stop = cosmic.live(\'https://late.example/new\', text => site2.textContent = text, {every: 5}); setTimeout(stop, 300)</script>"})`);
  ok('it asks',/connect to late.example/.test(await asked()??''),await t.ask());await p.click('#ask .yes');await rest();await wait(6500);
  ok('what it let go of is not read',!reached.some(x=>/late.example/.test(x)),reached);
  console.log(n+' checks');await ctx.close();process.exit();
})().catch(e=>{console.log('ERROR',e.message);process.exit(1);});
