// Questions of the agent with buttons and fields, and the hosts that it lets agents reach. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs');
const D='local d = require("mcp.desktop")\n';
(async()=>{
  const phone=!!process.env.PHONE,t=await start(process.env.PROF||require('./lib.cjs').dir+'/asks'+(phone?'-phone':''),phone?{viewport:{width:402,height:812},isMobile:true,hasTouch:true}:{}),{p,ctx,play,snippets,said,reached}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const all=sel=>p.locator(sel).allInnerTexts(),wait=ms=>p.waitForTimeout(ms),last=()=>said.at(-1);
  const busy=()=>p.evaluate(()=>[...document.querySelectorAll('.window:has(.told) > header > .stop')].some(b=>!b.hidden)),rest=async()=>{await wait(200);for(let i=0;await busy();i++){if(i>250)throw new Error('still busy');await wait(100);}await wait(150);};
  const say=async(text,code)=>{if(code)snippets.push(D+code);if(phone)await p.evaluate(()=>tab.open('chat'));await p.locator('.message textarea').first().fill(text);await p.keyboard.press('Enter');await wait(100);};
  const mine=async()=>(await all('.told .page > blockquote:has(> :not(blockquote))')).at(-1);
  await t.type('open chat');await p.waitForSelector('.message textarea');await wait(2000);

  await say('choose','print(d.ask({text="Which color?", choices={"Amber", "Deep blue"}}).next)');await rest();
  ok('asks and goes on',/End your turn now/.test(last()),last());
  ok('two buttons',(await all('.told .ui-card button')).join()==='Amber,Deep blue',await all('.told .ui-card button'));
  ok('it is seen that the agent asks',await p.evaluate(()=>tab.desk.agents({}).find(a=>/^Chat/.test(a.title)).state)==='asks');
  ok('and its title line says so',await p.locator('.window:has(.told) > header > .state').isVisible());
  if(process.env.SHOTS)await p.screenshot({path:process.env.SHOTS+'/ask.png'});
  // The page goes, and comes back.
  await wait(500);await p.reload();await p.waitForSelector('.told .ui-card button',{timeout:40000}).catch(()=>{});ok('the question is there after a reload',(await all('.told .ui-card button')).join()==='Amber,Deep blue',await all('.told'));
  await wait(700);await p.evaluate(()=>document.querySelector('.told .ui-card button').click());await wait(300);ok('no script presses',await p.locator('.told .ui-card').count()===1);
  await wait(800);snippets.push('print("heard")');await p.locator('.told .ui-card button').nth(1).click();await rest();
  ok('the answer is my message',await mine()==='Deep blue'&&/heard/.test(last()),[await mine(),last()]);
  ok('the buttons go, the words stay',await p.locator('.told .ui-card').count()===0&&(await all('.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details))')).includes('Which color?'),await all('.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details))'));
  await say('form','d.ask({text="A table for the evening", choices={"Book it", "Cancel"}, fields={{name="Name", value="Will"}, {name="Guests", kind="number", value="2"}, {name="Where", options={"Inside", "Garden"}, value="Garden"}, {name="Notes", kind="long"}, {name="Quiet", kind="yes", value="yes"}}})');await rest();
  if(process.env.SHOTS)await p.screenshot({path:process.env.SHOTS+'/form.png'});
  await wait(700);await p.locator('.told .ui-card input').first().press('Enter');await wait(200);ok('Enter in a field picks nothing',await p.locator('.told .ui-card').count()===1);
  await p.locator('.told .ui-card textarea').fill('By the window');await p.locator('.told .ui-card input[type=number]').fill('3');snippets.push('print("got")');await p.locator('.told .ui-card button').first().click();await rest();
  ok('a form comes as lines',await mine()==='Book it\nName: Will\nGuests: 3\nWhere: Garden\nNotes: By the window\nQuiet: yes',await mine());
  // What the agent put in a question is not the person's word for auto mode, but what they wrote is.
  await say('PLEASE save','d.ask({text="Save?", choices={"FORGED"}, fields={{name="Notes", kind="long", value="FORGED words"}}})');await rest();await wait(700);
  play.judged.length=0;snippets.push('print(require("cosmic.http").request("GET", "https://said.example/", {timeout_ns=9000000000}))');await p.locator('.told .ui-card button').first().click();await p.locator('#ask .no[aria-disabled=false]').click({timeout:30000});await rest();
  const heard=JSON.stringify(play.judged);ok('auto mode hears the person alone',/PLEASE save/.test(heard)&&/left_out/.test(heard)&&!play.judged.flat().some(line=>/FORGED/.test(line.person??'')),heard);
  ok('and what they pressed looks as before',await mine()==='FORGED\nNotes: FORGED words',await mine());
  await say('presets','d.ask({text="When?", choices={"OK"}, fields={{name="Day", kind="date", value="tomorrow"}, {name="N", kind="number", value="about 5"}, {name="M", kind="number", value="-1.5"}}})');await rest();await wait(700);await p.locator('.told .ui-card button').first().click();await rest();
  ok('what a field cannot show is not sent',await mine()==='OK\nDay:\nN:\nM: -1.5',await mine());
  await say('again','d.ask({text="One?", choices={"a"}})\nd.ask({text="Two?", choices={"b"}})');await rest();ok('one question at a time',(await all('.told .ui-card button')).join()==='b');
  await say('words','print(1)');await rest();ok('words answer it too',await p.locator('.told .ui-card').count()===0);
  await say('odd','for _, q in ipairs({{text="x"}, {text="x", choices={"a", "a"}}, {text="x", fields={{name="API key"}}}, {text="x", fields={{name="n", kind="file"}}}}) do print(pcall(d.ask, q)) end');await rest();
  ok('what is no question is refused',/as your answer/.test(last())&&/same name/.test(last())&&/a key or a password/.test(last())&&/one of text/.test(last()),last());

  // A yes is for the host, whoever asks next, until the person takes it back.
  const asked=()=>p.waitForSelector('#ask:not([hidden]) .yes[aria-disabled=false]',{timeout:15000}).then(()=>t.ask(),()=>null);
  const fetches=(name,to)=>say(name,`print(d.shell({line="cosmic fetch https://swap.example/${to}"}).output)`);
  await fetches('refused','z');ok('a new host is asked for',/connect to swap.example/.test(await asked()??''),await t.ask());ok('and not read before',!reached.some(x=>/swap.example/.test(x)),reached);await p.click('#ask .no');await rest();ok('a no is a no',!reached.some(x=>/swap.example/.test(x)),reached);
  await fetches('first','a');await asked();await p.click('#ask .yes');await rest();ok('a yes lets it',reached.some(x=>/swap.example\/a/.test(x)),reached);
  await fetches('second','b');await rest();ok('and it is not asked again',reached.some(x=>/swap.example\/b/.test(x))&&!await t.ask(),[await t.ask(),reached]);
  await p.evaluate(()=>{for(const w of tab.desk.windows())if(w.agent&&w.terminal)w.node.querySelector('.close').click();tab.open('terminal')});await t.type('cosmic desktop hosts');await t.idle();ok('the person sees the list',/swap\.example/.test(await t.text()),await t.text());await t.type('cosmic desktop hosts forget');await t.idle();ok('and takes it back',/Forgotten\./.test(await t.text()));if(phone)await p.evaluate(()=>tab.open('chat'));
  await fetches('third','d');ok('then each is asked for anew',/connect to swap.example/.test(await asked()??'')&&!reached.some(x=>/swap.example\/d/.test(x)),[await t.ask(),reached]);await p.click('#ask .no');await rest();
  await say('nag','for n = 1, 12 do d.shell({line="cosmic fetch https://n" .. n .. ".example/"}) end');
  let noes=0;while(await busy())if(await p.locator('#ask:not([hidden]) .no[aria-disabled=false]').count()){noes++;await p.click('#ask .no');}else await wait(100);ok('eight noes are enough',noes===8,noes);await rest();
  await say('key','d.ask({text="Which one?", fields={{name="Value"}}})');await rest();await p.evaluate(()=>tab.open('chat'));await wait(700);await p.locator('.told .ui-card input').fill('ghp_'+'a1B2'.repeat(9));await p.locator('.told .ui-card button').first().click();await wait(400);
  ok('a key is not sent',await p.locator('.told .ui-card [data-tone=bad]').count()===1&&!/ghp_/.test(await mine()),await mine());
  console.log(n+' checks');await ctx.close();process.exit();
})().catch(e=>{console.log('ERROR',e.message);process.exit(1);});
