// Remarks on words that are selected. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs');
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/comment'),{p,play}=t;
 const ok=(name,cond,seen)=>{console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
 const button=()=>p.locator('#comment:not([hidden])').count(),mine=()=>p.locator('.told .page > blockquote:has(> :not(blockquote))').last().innerText(),wait=ms=>p.waitForTimeout(ms);
 /** Selects `words` where `within` has them first. */
 const select=(within,words)=>p.evaluate(([within,words])=>{const root=[...document.querySelectorAll(within)].at(-1),walk=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf(words);if(at>=0){getSelection().setBaseAndExtent(walk.currentNode,at,walk.currentNode,at+words.length);return true;}}return false;},[within,words]);
 const comment=async text=>{await wait(400);await p.click('#comment');await p.fill('#remark textarea',text??'');await p.keyboard.press(text?'Enter':'Control+Enter');await wait(150);if(text){for(let i=0;i<100&&await p.evaluate(()=>!document.querySelector('.window:has(.told) > header > .stop').hidden);i++)await wait(100);await wait(200);}};
 await p.evaluate(()=>{const w=(name,text)=>tab.kernel.write(name,new TextEncoder().encode(text));return Promise.all([w('plan.md','# Plan\n\nFirst this.\n\n- then **that** one\n'),w('list.txt','one\ntwo\ntwo\nfour\n')]);});
 const keyed=on=>p.evaluate(on=>{tab.desk.windows().find(w=>w.key==="terminal 1").chat.on=on;},on);
 await keyed(false);await select('.term','browser');await wait(400);ok('no button while no model has a key',!await button());await keyed(true);
 await select('.term','in this browser');await wait(400);ok('a button with a key',await button());await p.click('#comment');ok('a new chat would get it',await p.locator('#remark select').innerText()==='A new chat');await p.keyboard.press('Control+Enter');await p.waitForSelector('.told .ui-feed');await wait(1200);
 ok('a comment opens the chat',/in this browser/.test(await p.locator('.ui-feed + .ui .ui-column').innerText()));await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.chat&&!w.terminal)));await p.click('.ui-feed + .ui .ui-row:has(.ui-column) button');
 await t.type('open chat');await p.waitForSelector('.told .ui-feed');await wait(1200);
 play.reply='The sky is blue. The sea is green.';await t.tells('hi');await p.waitForFunction(()=>/sea is green/.test(document.querySelector('.told').innerText)&&document.querySelector('.window:has(.told) > header > .stop').hidden,null,{timeout:20000});await wait(500);
 ok('it can be selected',await select('.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details))','sea is green'));await comment('no, blue');
 ok('words of an answer',await mine()==='> sea is green\n(you wrote that)\n\nno, blue',await mine());
 await t.type('open plan.md');await t.idle();await t.type('open list.txt');await wait(1000);
 await select('.window .page h1 ~ ul','that');await comment();
 const both=async()=>p.evaluate(()=>{const e=[...document.querySelectorAll('pre.text')].at(-1).firstChild;getSelection().setBaseAndExtent(e,8,e,13);});
 await both();await comment('swap these');
 ok('several, of files, with their lines',await mine()==='> that\n("plan.md", line 5)\n\n> two\n> f\n("list.txt", lines 3 to 4)\n\nswap these',await mine());
 ok('they go with the message',!await p.locator('.ui-feed + .ui .ui-column').count());
 // Notes wait for their agent, each with its remark, until all are sent.
 const line=async words=>{const was=(await t.text()).length;await t.type(words);await t.idle();return (await t.text()).slice(was+words.length);},id=await p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal).id);
 const add=async(within,words,remark)=>{await select(within,words);await wait(400);await p.click('#comment');await p.fill('#remark textarea',remark);await p.click('#remark button:text-is("Add")');await wait(200);};
 const heard=t.said.length;await add('.window .page h1 ~ ul','that','which?');await add('.window .page','First','why first?');
 ok('two notes wait, and nothing is sent',await p.locator('.noted').innerText()==='2 notes'&&t.said.length===heard,await p.locator('.noted').allInnerTexts());
 ok('their words are marked',await p.evaluate(()=>[...CSS.highlights.get('noted')].map(String).join())==='that,First');
 ok('the row has the remark',/^that\s*which\?$/.test(await p.locator('.ui-feed + .ui .ui-column').first().innerText()),await p.locator('.ui-feed + .ui .ui-column').first().innerText());
 const draft='> that\n("plan.md", line 5)\n\nwhich?\n\n> First\n("plan.md", line 3)\n\nwhy first?';
 ok('the draft is a file',(await line(`cat /dev/windows/${id}/draft`)).includes(draft),await t.text());ok('which is only read',/only read/.test(await line(`echo x > /dev/windows/${id}/draft`)));
 await p.evaluate(()=>tab.kernel.write('s.sh',new TextEncoder().encode('send\n')));ok('no script sends them',/only a person sends notes/.test(await line('sh s.sh'))&&await p.locator('.noted').isVisible());
 await select('.window .page','First');await wait(400);await p.click('#comment');await p.keyboard.type('gone');await p.keyboard.press('Escape');ok('Escape drops one',!await p.locator('#remark').isVisible()&&await p.locator('.noted').innerText()==='2 notes');
 await p.evaluate(()=>tab.kernel.write('x.sh',new TextEncoder().encode('send\n')));ok('nor one that is given the word',/only a person sends notes/.test(await line('sh x.sh send'))&&/only a person sends notes/.test(await line('sh x.sh "tidy; send"')));
 // One that is chosen and closes takes none, and the remark stays.
 await p.evaluate(()=>tab.open('agent'));await wait(1200);await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.path==='plan.md')));await select('.window .page','First');await wait(400);await p.click('#comment');await p.fill('#remark textarea','kept');const other=await p.evaluate(id=>tab.desk.windows().find(w=>w.chat&&!w.terminal&&w.id!==id).id,id);
 await p.selectOption('#remark select',other);await p.evaluate(id=>{const w=tab.desk.windows().find(w=>w.id===id);w.sure=true;w.shut();},other);await p.click('#remark button:text-is("Add")');ok('a chat that is closed gets none',/closed/.test(await p.locator('#remark .bad').innerText())&&await p.locator('#remark textarea').inputValue()==='kept');
 await p.click('#remark [aria-label="Drop this remark"]');ok('the button drops it',!await p.locator('#remark').isVisible());
 await wait(3000);await p.reload();await t.idle();await p.locator('.noted').waitFor();await wait(1500);ok('they are there after a reload',await p.locator('.noted').innerText()==='2 notes'&&!await p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal).shown.box.value),await p.locator('.noted').innerText());
 ok('send says how many',/sent 2 notes/.test(await line('send')));await wait(1500);ok('send sends them all',await mine()===draft&&!await p.locator('.noted').isVisible()&&!await p.evaluate(()=>CSS.highlights.has('noted')),await mine());
 ok('and has no more',/no notes wait/.test(await line('send')));await line(`tell ${id} please look at the plan`);await wait(1500);ok('tell says words at once',await mine()==='please look at the plan',await mine());await line(`tell ${id} "fix a; then b" && echo said`);await wait(1500);ok('with a sign in quotes too',await mine()==='fix a; then b',await mine());
 await p.evaluate(id=>tab.kernel.write('s.sh',new TextEncoder().encode(`tell ${id} from a script\n`)),id);await line('sh s.sh');await wait(1500);ok('a script is not the person',await mine()==='From a line in a terminal:\n\nfrom a script',await mine());
 await t.type('edit list.txt');await p.waitForSelector('.editor textarea');await wait(500);
 await p.evaluate(()=>{const e=document.querySelector('.editor textarea');e.focus();e.setSelectionRange(4,7);});await comment();
 ok('of a text that is edited',(await p.locator('.ui-feed + .ui .ui-column').innerText())==='two');
 await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.chat&&!w.terminal)));await p.click('.ui-feed + .ui .ui-row:has(.ui-column) button');await wait(600);ok('one is left out again',!await p.locator('.ui-feed + .ui .ui-column').count());
 await t.type('echo sk-or-v1-0123456789abcdef hello');await t.idle();await select('.term','sk-or-v1-0123456789abcdef hello');await comment('what is this');
 ok('a key in a terminal does not go along',/hello/.test(await mine())&&!/0123456789/.test(await mine())&&/in the terminal of window \w+/.test(await mine()),await mine());
 const sent=async line=>{await t.type(line);await t.idle();for(let i=0;i<60&&(await p.evaluate(()=>!document.querySelector('.window:has(.told) > header > .stop').hidden)||i<5);i++)await wait(100);await wait(300);return mine();};
 let got=await sent("printf 'one\\ntwo sk-or-v1-0123456789abcdef\\n' | comment why is this");ok('a line of the shell comments on what it prints',/^> one\n> two .*\n\(what went into comment by the line `printf .*\)\n\nwhy is this$/.test(got)&&!/0123456789/.test(got),got);
 got=await sent('comment shorter, please < plan.md');ok('and on a file',/^> # Plan\n[^]*shorter, please$/.test(got),got);
 await t.type('comment what; echo status $?');await t.idle();ok('but not on nothing',/usage: comment[^]*status 2/.test(await t.text()),(await t.text()).slice(-300));
 // What waits for the next message stays, and so does the caret.
 await select('.window .page h1 ~ ul','that');await comment();got=await sent('seq 1 90000 | comment how many');ok('a long text in part, alone',/^> 1\n[^]* …[^]*> 90000\n/.test(got)&&got.length<20000&&!/plan\.md/.test(got),got.slice(0,200)+got.length);
 ok('the words that waited still wait',await p.locator('.ui-feed + .ui .ui-column').innerText()==='that');ok('the caret stays in the terminal',await p.evaluate(()=>!!document.activeElement.closest('.term')));await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.chat&&!w.terminal)));await p.click('.ui-feed + .ui .ui-row:has(.ui-column) button');
 await t.type('open files');await p.waitForSelector('.window .ui-rows, .window[class*=apps], .window .body');await wait(1500);
 if(await select('.window:last-of-type .body','plan.md')){await comment('this one');ok('words of an app',/in window \w+, "Files"/.test(await mine()),await mine());}else ok('words of an app',false);
 const model=await p.evaluate(()=>getSelection().isCollapsed);ok('the selection is gone',model);
 // Run enters one line, in the folder of its file, and leaves several at the prompt. Open is there for what names something.
 const there=async()=>{await wait(500);return p.evaluate(()=>[...document.querySelectorAll('#selected:not([hidden]) button:not([hidden])')].map(one=>one.textContent).join());};
 await p.evaluate(()=>{const w=(name,text)=>tab.kernel.write(name,new TextEncoder().encode(text));return Promise.all([w('my dir/how.txt','wc -w how.txt\nls\n'),w('page.html','<p>the grebe dives</p>')]);});
 await p.evaluate(()=>tab.desk.view('my dir/how.txt'));const how='.window:has(h2[title^="my dir"]) pre.text, .window.front pre.text';await p.waitForSelector(how);
 await select(how,'wc -w how.txt');ok('a line can run',await there()==='Run,Comment',await there());await p.click('#run');await wait(700);await t.idle();ok('and does so beside its file',/\(cd ~\/'my dir' && wc -w how\.txt\)\s+4 how\.txt/.test(await t.text()),(await t.text()).slice(-300));
 await p.evaluate(how=>{const w=tab.desk.windows().find(w=>w.path==='my dir/how.txt');tab.desk.front(w);const e=w.body.querySelector('pre.text');getSelection().selectAllChildren(e);},how);await there();await p.click('#run');await wait(500);
 ok('two lines wait at the prompt',await p.locator('.window.first .live .entry').inputValue()==="(cd ~/'my dir' || exit; wc -w how.txt; ls)",await p.locator('.window.first .live .entry').inputValue());await p.locator('.window.first .live .entry').fill('');
 await p.evaluate(()=>tab.desk.front(tab.desk.windows().find(w=>w.path==='my dir/how.txt')));await select(how,'how.txt');ok('a name can be opened',/^Open/.test(await there()),await there());
 await p.evaluate(()=>tab.kernel.write('my dir/b.txt',new TextEncoder().encode('the bittern')));await p.evaluate(()=>tab.kernel.write('my dir/how.txt',new TextEncoder().encode('b.txt')));await wait(500);await select(how,'b.txt');await there();await p.click('#open');await wait(700);ok('and is',await p.evaluate(()=>tab.desk.windows().some(w=>w.path==='my dir/b.txt')),await p.evaluate(()=>tab.desk.windows().map(w=>w.path)));
 // A page in a frame tells what is selected there. It cannot have it run.
 await p.evaluate(()=>tab.desk.view('page.html'));let inner;for(let i=0;i<100&&!inner;i++){await wait(100);for(const f of p.frames())if(f!==p.mainFrame()&&await f.evaluate(()=>/grebe/.test(document.body?.innerText)&&!document.querySelector('iframe')).catch(()=>false))inner=f;}
 await inner.locator('p').click();await inner.evaluate(()=>getSelection().selectAllChildren(document.querySelector('p')));ok('words of a page in a frame',await there()==='Comment',await there());await p.click('#comment');await p.keyboard.press('Control+Enter');await wait(300);
 ok('and where they are from',await p.locator('.ui-feed + .ui .ui-column').innerText()==='the grebe dives');
 // A chat that an agent or a program closes keeps its notes, as a message that was not sent.
 await select('.window .page','First');await wait(400);await p.click('#comment');await p.fill('#remark textarea','third');await p.selectOption('#remark select',id);await p.click('#remark button:text-is("Add")');await p.evaluate(id=>{const hand=tab.kernel.hand();return hand.does('close',{window:id}).finally(()=>hand.end());},id);await wait(1500);
 await line(`open ${id}`);await p.waitForSelector('.told .ui-feed');await wait(800);ok('a chat that closes keeps its notes',/> First\n[^]*third/.test(await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).shown.box.value,id)));
 await t.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
