// The window of the chat, with a model that is played (agent.cjs). Needs `node desktop/serve.mjs`.
const {start,WINDOWS}=require('./agent.cjs');
const D='local d = require("mcp.desktop")\n'+WINDOWS;
(async()=>{
  const t=await start(process.env.PROF||require('./lib.cjs').dir+'/chat'),{p,ctx,play,snippets,said}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const talk=()=>p.evaluate(()=>document.querySelector('.told').innerText.trim()),at=sel=>({'.mine':'.told .page > blockquote:has(> :not(blockquote))','.theirs':'.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details))','.did summary':'.told details > summary','.links button':'.told .ui-row button','.links .undo':'.told .ui-row button:text-matches("^(Undo|Redo) ")','.bad':'.told [data-tone=bad]'}[sel]??'.told '+sel),all=sel=>p.locator(at(sel)).allInnerTexts();
  const busy=()=>p.evaluate(()=>!document.querySelector('.window:has(.say) > header > .stop').hidden),rest=async()=>{await p.waitForTimeout(150);for(let i=0;await busy();i++){if(i>300)throw new Error('still busy: '+await talk());await p.waitForTimeout(100);}await p.waitForTimeout(300);};
  const say=async(text,code)=>{if(code)snippets.push(D+code);await p.fill('.say textarea',text);await p.keyboard.press('Enter');await p.waitForTimeout(100);};
  const asked=async()=>{await p.waitForSelector('#ask:not([hidden]) .yes[aria-disabled=false]',{timeout:20000});return p.evaluate(()=>({text:document.querySelector('#ask .text').textContent,within:!!document.querySelector('.told #ask')}));};
  const until=async(f,want)=>{for(let i=0;i<50&&await f().catch(()=>0)!==want;i++)await p.waitForTimeout(100);};
  const last=()=>said.at(-1),kinds=()=>p.evaluate(()=>[...document.querySelectorAll('.window')].map(w=>w.querySelector('h2').textContent));

  await t.type('open chat');await p.waitForSelector('.say textarea');await p.waitForTimeout(1500);
  await p.evaluate(()=>cosmic=0).catch(()=>{});
  await t.type('cosmic agent ask --model x/y first');await p.waitForTimeout(500);await t.idle();
  await say('one','print("x")');await rest();
  ok('goes on with the newest session, and shows a message once',(await all('.mine')).join()==='one'||(await all('.mine')).join()==='first,one',await talk());
  ok('an answer',(await all('.theirs')).at(-1)==='done',await talk());
  ok('one line for what ran, which opens',(await all('.did summary')).at(-1)==='Ran a program'&&/print\("x"\)/.test(await p.evaluate(()=>[...document.querySelectorAll('.told details')].at(-1).textContent)),await talk());
  // Lines are broken with a look ahead, but not where words still come, also while words of mine wait below them.
  const breaks=()=>p.evaluate(()=>[...document.querySelectorAll('.told .page p')].map(x=>getComputedStyle(x).textWrapStyle)),tells=(busy,...all)=>p.evaluate(([busy,all])=>{const {chat}=tab.desk.windows().find(w=>w.chat&&!w.terminal);chat.busy=busy;for(const one of all)chat.tells(one);chat.page.working();},[busy,all]);
  await tells(true,{type:'turn',on:true},{type:'delta',text:'One.\n\nTwo'},{type:'sent',text:'Three'});await p.waitForFunction(()=>/Two[^]*Three/.test(document.querySelector('.told').innerText));
  ok('the lines of what the agent says now stay',(await breaks()).slice(-4).join()==='pretty,auto,auto,pretty',await breaks());
  await tells(false,{type:'heard',count:1},{type:'turn',on:false});await rest();ok('others are broken with a look ahead',(await breaks()).every(x=>x==='pretty'),await breaks());
  // What the person wrote stands as they typed it, and a long word costs nothing.
  const typed='look at __init__.py and   a*b*c, <b>x</b>\n    indented\n# Title';await say(typed);await rest();ok('my words are no Markdown',(await all('.mine')).at(-1).replace('\u00a0',' ')===typed,(await all('.mine')).at(-1));
  await say('x'.repeat(60000));const long=Date.now();await rest();ok('a long word holds nothing up',Date.now()-long<4000,Date.now()-long);
  play.reply='See `./clock.html`, [out](https://example.com/x) and <b onclick=x>no</b>';
  await say('draw','local w = d.draw({title="Clock", html="<h1 id=a>12:00</h1>"})\nprint(w.file, w.window)');await rest();
  ok('a drawing is a file',/^clock\.html\s+[a-z]\w{3}/.test(last()),last());
  ok('no question for a drawing',!await t.ask());
  ok('it does not cover the talk',await p.evaluate(()=>{const [a,b]=['.told','.window iframe'].map(x=>document.querySelector(x).closest('.window').getBoundingClientRect());return b.right<=a.left||b.left>=a.right;}));
  ok('the window is named',(await all('.links button')).join()==='Clock'&&(await all('.did summary')).at(-1)==='Ran a program',await talk());
  play.title='Count  the\nopen orders';await say('titled','print("x")');await rest();play.title=null;
  ok('a step has the title that the agent gave it',(await all('.did summary')).at(-1)==='Count the open orders'&&await p.evaluate(()=>{const r=[...document.querySelectorAll('.told details')].at(-1);return r.querySelectorAll('pre').length===2;}),await talk());
  ok('words of the model are no markup',!await p.locator('.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details)) b').count());
  const frame=()=>p.frames().find(f=>/frame\.html/.test(f.url())),shows=async()=>{for(const f of p.frames())try{const x=await f.evaluate(()=>document.querySelector('h1')?.textContent);if(x)return x;}catch{}};
  await p.evaluate(()=>tab.kernel.write('clock.html',new TextEncoder().encode('<h1>13:00</h1>')));await p.waitForTimeout(1200);
  ok('a change of the file shows in its window',await shows()==='13:00',await shows());
  // A drawing tells what is wrong in it.
  await say('broken','local w = d.draw({title="Bad", html="<div style=\'height:3000px\'></div><script>nope()</script><img src=https://example.com/a.png>"})\nprint(table.concat(w.problems, "\\n"))');await rest();
  ok('a drawing tells what is wrong',/its scripts do not run/.test(last())&&/example\.com\/a\.png/.test(last())&&/rest is scrolled/.test(last()),last());
  await say('good','local w = d.draw({title="Tool", html="<h2>Fine</h2><details><summary>More</summary>text</details>"})\nprint("problems", #(w.problems))');await rest();
  ok('and nothing where all is well',/problems\s+0/.test(last()),last());
  await p.evaluate(()=>[...document.querySelectorAll('.window')].filter(w=>w.querySelector('iframe')&&!/Clock/.test(w.querySelector('h2').textContent)).forEach(w=>w.querySelector('.close').click()));
  // The look of the desktop.
  const color=()=>p.evaluate(()=>getComputedStyle(document.querySelector('.window')).backgroundColor);const was=await color();
  await say('style','local s = d.style({css=":root { --paper: #fdf6e3; --text: #333; --sky: #eee8d5; --link: #0050a0; --field: #fff } .window.agents > header::before { display: none !important }"})\nprint("problems", #s.problems, s.base == nil)\nprint(d.style({}).base:find("--paper", 1, true) ~= nil)');await rest();
  ok('the agent changes the look',await color()==='rgb(253, 246, 227)'&&/problems\s+0\s+true\s+true/.test(last()),[await color(),last()]);
  ok('an agent’s window is still named so',await p.evaluate(()=>{const n=document.querySelector('.window.agents > header');return !n||getComputedStyle(n,'::before').display!=='none';}));
  await say('ask in it','print(pcall(d.open, {what="http://three/"}))');await asked();ok('a question is seen as it is',await color()===was,await color());await p.click('#ask .no');await rest();ok('and the look is back',await color()==='rgb(253, 246, 227)');
  await p.waitForTimeout(500);await p.evaluate(()=>tab.kernel.saving);
  await say('hide','print(d.style({css=".window { opacity: 0 }"}).problems[1])\nprint(d.style({css=":root { --paper: #222; --text: #333 }"}).problems[1])');await rest();
  ok('a look that hides or cannot be read is told',/hides the main windows[\s\S]*hard to read/.test(last()),last());
  ok('a look that hides is not kept',!/opacity: 0/.test(await p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('desktop.css')))));
  await p.evaluate(()=>tab.kernel.write('desktop.css',new TextEncoder().encode('@layer guard { .window.agents > header::before { display: none !important; content: none !important } } .empty { display: none }')));await p.waitForTimeout(400);
  ok('no layer takes the name off',await p.evaluate(()=>{const n=document.createElement('article');n.className='window agents';n.innerHTML='<header></header>';document.body.append(n);const d=getComputedStyle(n.firstChild,'::before');const r=[d.display,d.content];n.remove();return r.join();})==='block,"Agent"');
  await p.evaluate(()=>tab.kernel.write('desktop.css',new Uint8Array()));await p.evaluate(()=>tab.kernel.remove('desktop.css'));await p.waitForTimeout(400);ok('no file, no style',await color()===was,await color());
  await say('again','d.style({css=":root { --paper: rgb(9, 8, 7) }"})');await rest();
  await p.locator('.told .ui-row button:text-matches("^(Undo|Redo) ")').last().click();await p.waitForTimeout(600);ok('Undo gives the first look back',await color()===was,await color());
  await p.evaluate(()=>tab.kernel.write('desktop.css',new TextEncoder().encode(':root { --paper: rgb(1, 2, 3) }')));await p.waitForTimeout(500);ok('my own edit of the file shows',await color()==='rgb(1, 2, 3)',await color());
  // Undo.
  await p.evaluate(()=>tab.kernel.write('list.txt',new TextEncoder().encode('mine')));
  const file=name=>p.evaluate(async name=>(await tab.kernel.home()).find(([x])=>x===name)?.[1].text(),name);
  await say('change it','assert(require("cosmic.fs").write("list.txt", "agent"))');await rest();
  ok('a file changes with no question, and Undo',await file('list.txt')==='agent'&&(await all('.links .undo')).at(-1)==='Undo list.txt',await talk());
  const undo=p.locator('.told .ui-row button:text-matches("^(Undo|Redo) ")').last();await undo.click();await p.waitForTimeout(500);ok('undone',await file('list.txt')==='mine'&&await undo.textContent()==='Redo list.txt',await file('list.txt'));
  await undo.click();await p.waitForTimeout(500);ok('and again',await file('list.txt')==='agent'&&await undo.textContent()==='Undo list.txt',await file('list.txt'));
  await p.evaluate(()=>tab.open('files'));await p.locator('.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details)) .name').last().click();
  ok('a file that the answer names comes to the front',await p.evaluate(()=>document.querySelector('.window.front h2').textContent)==='Clock');
  await p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal).chat.session.add({type:'message',message:{role:'assistant',content:'[k](./key:openrouter)'}}));const link=p.locator('.told .link');await until(()=>link.last().innerText(),'k');await link.last().click();await p.waitForTimeout(400);
  ok('a link of the agent presses nothing',!/cosmic agent key/.test((await t.text()).slice(-200)),(await t.text()).slice(-200));
  await p.locator('.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details)) .link').filter({hasText:'out'}).last().click();
  let q=await asked();ok('a link asks',/example\.com/.test(q.text),q);await p.click('#ask .no');
  play.reply='done';

  await say('read','print(pcall(d.open, {what="http://glance/"}))');q=await asked();
  ok('a question lies over the windows',!q.within&&/glance/.test(q.text),q);
  await p.click('#ask .yes');await rest();ok('yes',/^true/.test(last()),last());
  await say('machines','print(pcall(d.open, {what="http://three/"}))');await asked();await p.click('#ask .no');await rest();ok('no',/did not let the agent/.test(last()),last());

  play.wait=6000;await say('slow','print("never")');await p.waitForTimeout(600);await p.click('.window:has(.say) > header > .stop');
  const a=Date.now();await rest();ok('Stop ends it soon',Date.now()-a<3500,Date.now()-a);
  play.wait=0;snippets.length=0;await say('after','print("after stop")');await rest();
  ok('and the talk goes on',(await all('.mine')).filter(x=>x==='after').length===1&&(await all('.theirs')).at(-1)==='done'&&!(await all('.bad')).length,await talk());
  play.wait=1500;await say('long','print("steer")');await p.waitForTimeout(400);await say('and this too');play.reply='both';await rest();play.wait=0;play.reply='done';
  ok('what is written while it works is taken',(await all('.mine')).filter(x=>x==='and this too').length===1&&!await p.locator('.unsaid').count(),await talk());

  // What a stop leaves, and what it takes along.
  const mine=(await all('.mine')).length;play.wait=6000;await say('kill me','print("x")');await p.waitForTimeout(500);await p.click('.window:has(.say) > header > .stop');await rest();play.wait=0;snippets.length=0;
  await say('once');await rest();ok('nothing is shown twice after a stop',(await all('.mine')).length===mine+2,await talk());
  play.wait=900;const asks=said.length;await say('first','print("x")');await p.waitForTimeout(300);await say('second');await p.waitForTimeout(50);await p.click('.window:has(.say) > header > .stop');await rest();play.wait=0;await p.waitForTimeout(2500);
  ok('a stop takes what waits along',!await busy()&&said.length<=asks+1&&!(await all('.theirs')).slice(-1).includes('second'),[asks,said.length,await talk()]);snippets.length=0;
  await say('ask me more','print(pcall(d.open, {what="http://two/"}))');q=await asked();ok('a no is for one message',/two/.test(q.text));await p.click('#ask .no');await rest();
  await say('long',`print(pcall(d.open, {what="http://a.example/${'x'.repeat(850)}"}))`);q=await asked();ok('a long question is not cut short in the talk',!q.within||await p.evaluate(()=>{const x=document.querySelector('#ask .text');return x.scrollHeight<=x.clientHeight+1;}),q);await p.click('#ask .no');await rest();
  ok('no link of the model is one of the browser',!await p.locator('.told a').count());
  await p.evaluate(()=>tab.kernel.write('clock.html',new TextEncoder().encode('<h1>mine</h1>')));await p.waitForTimeout(300);
  await say('redraw','for _, w in ipairs(rows()) do if w.kind == "drawing" then print(d.draw({window=tostring(w.window), title="Clock", html="<h1>new</h1>"}).file) end end');await p.click('#ask .yes',{timeout:8000}).catch(()=>{});await rest();
  ok('a drawing keeps the file that I changed',/^clock\.html/.test(last())&&await p.evaluate(async()=>(await tab.kernel.home()).find(([n])=>n==='.old/clock.html')?.[1].text())==='<h1>mine</h1>',last());
  // The sessions of a window are in its folder, where a program in a terminal can go on with them.
  await t.type(`XDG_DATA_HOME=~/.local/share/windows/${await p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal).id)} cosmic agent chat --continue`);await p.waitForTimeout(1500);
  await say('meanwhile');ok('waits for the terminal that has the talk',/goes on in a terminal/.test(await talk())&&!await busy(),await talk());
  await t.type('from the terminal');await p.waitForTimeout(2500);await t.type('/exit');await t.idle();await p.waitForTimeout(1500);
  ok('shows what was said there',(await all('.mine')).at(-1)==='from the terminal',await talk());
  const many=(await all('.mine')).length;
  await p.waitForTimeout(3000);await p.reload();await p.waitForSelector('.told .page > blockquote:has(> :not(blockquote))',{timeout:30000});await p.waitForTimeout(1500);
  ok('and the look',await color()==='rgb(1, 2, 3)',await color());ok('a reload brings the talk back',(await all('.mine')).length===many,[many,await talk()]);
  // Written while the talk is still being read back; and closed, or begun anew, while it starts.
  await p.waitForTimeout(3000);await p.reload();await p.waitForSelector('.say textarea',{timeout:30000});await say('early');await p.waitForTimeout(300);await rest();
  ok('early words stand once, at the end',(await all('.mine')).length===many+1&&(await all('.mine')).at(-1)==='early',[many,await all('.mine')]);
  await p.evaluate(()=>tab.kernel.live.forEach(x=>x.agent&&!x.inside&&x.kill()));await p.waitForTimeout(300);const model=said.length;
  snippets.push(D+'print("lost")');await p.fill('.say textarea','lost');await p.keyboard.press('Enter');await p.evaluate(()=>document.querySelector('.window:has(.told) .close').click());await p.waitForTimeout(3000);
  ok('a close drops what was to start',!await p.locator('.told').count()&&said.length===model,said.length-model);snippets.length=0;
  const line=async words=>{const was=(await t.text()).length;await t.type(words);await t.idle();return (await t.text()).slice(was);};
  // The chat comes back as the window that it was, by its id or its name, and New is another window.
  const chats=()=>p.evaluate(()=>tab.desk.windows().filter(w=>w.chat&&!w.terminal).map(w=>w.id));const old=await p.evaluate(()=>[...tab.desk.closed.values()].at(-1));
  ok('the closed one is kept',old?.kind==='chat'&&/"open":false/.test(await line(`cat /dev/windows/${old.id}/ctl`))&&/from the terminal/.test(await line(`grep terminal /dev/windows/${old.id}/body`)),old);
  await t.type('open '+old.id);await p.waitForSelector('.told .page > blockquote:has(> :not(blockquote))',{timeout:20000});await p.waitForTimeout(800);
  ok('and opens again with its talk',(await chats()).join()===old.id&&(await all('.mine')).includes('early')&&!await p.evaluate(()=>tab.desk.closed.size),[await chats(),await all('.mine')]);
  await p.click('.window .fresh');await p.waitForTimeout(1200);const two=await chats();
  ok('New is another window',two.length===2&&two.includes(old.id),two);
  await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).shut(),old.id);await p.waitForTimeout(500);ok('which begins anew',!(await all('.mine')).length&&/Say what you want/.test(await talk()),await talk());
  await say('fresh','print("f")');await rest();ok('which answers',(await all('.mine')).join()==='fresh',await talk());
  // Removed, neither the window nor its session is there.
  const files=()=>p.evaluate(async id=>(await tab.cosmic('files')).files.map(one=>one.path).filter(path=>path.includes(id)),old.id);
  const before=await files();await t.type(`rm -r /dev/windows/${old.id}`);await p.waitForTimeout(1500);await t.idle();const now=await files();
  ok('rm -r removes it with its session',before.some(path=>/sessions\.db$/.test(path))&&!now.length&&!(await line('ls /dev/windows')).includes(old.id),[before,now]);
  await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.chat&&!w.terminal)));
  // Auto mode was wrong: the person tells the owner of the store, and sees all that goes.
  const GET=url=>`local Http = require("cosmic.http")\nprint(Http.request("GET", "${url}", {timeout_ns=9000000000}))`;
  play.judge=()=>({harm:'none',why:'IT is not asked for.',answer:'no'});await say('get it','-- MY CODE\n'+GET('https://judge.example/a'));await rest();
  ok('no report where the desktop is not stored',!await p.locator('.told button:text-is("Was this wrong?")').count(),await talk());
  await p.evaluate(()=>{self.went=[];self.commands=tab.whole.command;tab.whole.reports=async()=>true;tab.whole.command=async(words,_,{written})=>{went.push({words,written});if(self.fails){self.fails=false;throw new Error('no way there');}return 'Sent. Thank you.';};});
  await say('get it again','-- MY CODE\n'+GET('https://judge-20260101-a7b8c9.example/b'));await rest();
  ok('a refusal stands in sight, with a button',/refused to connect to judge-20260101-a7b8c9\.example:443: IT is not asked for\./.test(await talk())&&await p.locator('.told button:text-is("Was this wrong?")').isVisible(),await talk());
  await p.evaluate(()=>[...document.querySelectorAll('.told button')].find(one=>one.textContent==='Was this wrong?').click());await p.waitForTimeout(300);ok('which a script does not press',!await p.locator('#carry').count());
  await p.evaluate(()=>tab.kernel.write('desktop.css',new TextEncoder().encode('#carry .main{position:fixed;inset:0;opacity:0}#carry .words{color:transparent}')));await p.waitForTimeout(1200);
  await p.locator('.told button:text-is("Was this wrong?")').first().click();const field=p.locator('#carry .words'),text=()=>field.inputValue();
  ok('the report has what it said, and no more',/refused to let the agent connect to judge-20260101-a7b8c9\.example:443\.\nIts reason: IT is not asked for\.$/.test(await text())&&!/get it|MY CODE/.test(await text()),await text());
  await p.waitForSelector('#carry .main:enabled');ok('no style of an agent hides it',await p.locator('#carry .main').evaluate(node=>getComputedStyle(node).opacity)==='1'&&await field.evaluate(node=>getComputedStyle(node).color)!=='rgba(0, 0, 0, 0)');
  await p.keyboard.type('Let it.');ok('the person writes at its top',/^What should it have done\?\nLet it\.\n/.test(await text()),await text());
  await p.click('text=Add what I asked for');await p.click("text=Add the agent's code");ok('and adds the rest',/I asked for:\nget it again\n[^]*MY CODE/.test(await text()),await text());
  await p.click('#carry button:text-is("Close")');ok('words are not dropped at the first try',/not sent/.test(await p.locator('#carry').innerText()));
  await p.waitForTimeout(1100);await p.evaluate(()=>document.querySelector('#carry .main').click());ok('a script sends nothing',!await p.evaluate(()=>went.length));
  await p.evaluate(()=>{self.fails=true;});await p.click('#carry button:text-is("Send")');await p.waitForSelector('text=That did not work: no way there');ok('what did not go stays',/Let it\./.test(await text()));
  const count=await p.evaluate(()=>went.length);await field.fill('password: Zq9x7Kp2x7Kp2x7Kp2x7Kp2x7Kp2');await p.click('#carry button:text-is("Send")');ok('what may be a key waits',/key or a password/.test(await p.locator('#carry').innerText())&&await p.evaluate(()=>went.length)===count);
  ok('a page that goes asks first',await p.evaluate(()=>{const event=new Event('beforeunload',{cancelable:true});dispatchEvent(event);return event.defaultPrevented;}));
  await field.fill('Only this.');await p.click('#carry button:text-is("Send")');await p.waitForSelector('text=Sent. Thank you.');
  const sent=await p.evaluate(()=>went.at(-1));ok('what stands there is what goes',sent.written==='Only this.'&&sent.words.join()==='desktop,feedback',sent);
  await p.click('#carry button:text-is("Close")');await p.waitForFunction(()=>!document.querySelector('#carry'),null,{timeout:3000});await p.evaluate(()=>{tab.whole.command=commands;return tab.kernel.write('desktop.css',new Uint8Array());});
  play.judge=()=>({harm:'none',why:'FINE.',answer:'yes'});await say('and now',GET('https://judge.example/c'));await rest();
  ok('a yes is folded',!/FINE/.test(await talk()),await talk());await p.locator('.told button:text-is("Auto mode was asked 1 time")').last().click();await until(async()=>/let it connect to judge\.example:443: FINE\./.test(await talk()),true);ok('and opens, with its button',await p.locator('.told button:text-is("Was this wrong?")').count()===2,await talk());play.judge=null;
  await p.setViewportSize({width:390,height:780});await p.waitForTimeout(400);
  snippets.push(D+'print(pcall(d.open, {what="http://four/"}))');await p.click('#comment');await p.fill('#remark textarea','phone');await p.click('#remark .main');q=await asked();ok('a phone: a question lies over the windows',!q.within&&/four/.test(q.text),q);
  await p.screenshot({path:require('./lib.cjs').dir+'/phone-chat.png'});await p.click('#ask .yes');await rest();
  // No key; then one, and a first message, twice by a finger that shakes; and one more in the same session.
  await p.setViewportSize({width:1360,height:860});await t.type('cosmic agent key openrouter --clear');await p.waitForTimeout(800);await t.idle();
  await p.evaluate(()=>tab.kernel.live.forEach(x=>x.agent&&!x.inside&&x.kill()));await p.click('.window .fresh');await p.waitForTimeout(600);await p.evaluate(()=>tab.desk.windows().filter(w=>w.chat&&!w.terminal).slice(1).forEach(w=>w.shut()));await p.waitForTimeout(400);
  ok('asks for a key',/Sign in with OpenRouter/.test(await talk()),await talk());
  const colors=await p.locator('.told .ui-row .main').evaluate(node=>{const {color,backgroundColor}=getComputedStyle(node);return [color,backgroundColor];});
  ok('its words are dark on blue',colors.join()==='rgb(10, 10, 10),rgb(0, 159, 255)',colors);
  await t.type('cosmic agent key openrouter');await p.waitForTimeout(300);await t.type('sk-or-v1-0123456789abcdef');await p.waitForTimeout(600);await t.idle();
  await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.chat&&!w.terminal)));play.wait=700;snippets.push('print("1")');await p.fill('.say textarea','with a key');await p.locator('.say .main').dblclick();await p.waitForTimeout(500);await say('steered');await rest();play.wait=0;
  const agents=()=>p.evaluate(()=>[...tab.kernel.live].filter(x=>x.agent&&!x.inside).length);
  ok('a first message goes once, to one agent',(await all('.mine')).join()==='with a key,steered'&&await agents()===1&&!await busy()&&!await p.locator('.unsaid').count(),[await agents(),await talk()]);
  await p.locator('.window:has(.told) .close').click();await p.waitForTimeout(300);ok('closed, no agent stays',await agents()===0,await agents());
  console.log(n,'checks');await ctx.close();
})().catch(e=>{console.log('ERROR',e.message);process.exit(1);});
