// Remarks on words that are selected. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs');
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/comment'),{p,play}=t;
 const ok=(name,cond,seen)=>{console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
 const button=()=>p.locator('#comment:not([hidden])').count(),mine=()=>p.locator('.told .page > blockquote:has(> :not(blockquote))').last().innerText(),wait=ms=>p.waitForTimeout(ms);
 /** Selects `words` where `within` has them first. */
 const select=(within,words)=>p.evaluate(([within,words])=>{const root=[...document.querySelectorAll(within)].at(-1),walk=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);while(walk.nextNode()){const at=walk.currentNode.data.indexOf(words);if(at>=0){getSelection().setBaseAndExtent(walk.currentNode,at,walk.currentNode,at+words.length);return true;}}return false;},[within,words]);
 const comment=async text=>{await wait(400);await p.click('#comment');if(text){await p.fill('.say textarea',text);await p.keyboard.press('Enter');await wait(150);for(let i=0;i<100&&await p.evaluate(()=>!document.querySelector('.say .stop').hidden);i++)await wait(100);await wait(200);}};
 await p.evaluate(()=>{const w=(name,text)=>tab.kernel.write(name,new TextEncoder().encode(text));return Promise.all([w('plan.md','# Plan\n\nFirst this.\n\n- then **that** one\n'),w('list.txt','one\ntwo\ntwo\nfour\n')]);});
 const keyed=on=>p.evaluate(on=>{tab.desk.windows().find(w=>w.main).chat.on=on;},on);
 await keyed(false);await select('.term','somewhere');await wait(400);ok('no button while no model has a key',!await button());await keyed(true);
 await select('.term','machine, somewhere');await wait(400);ok('a button with a key',await button());await p.click('#comment');await p.waitForSelector('.say textarea');await wait(1200);
 ok('a comment opens the chat',/somewhere/.test(await p.locator('.quotes p span').innerText()));await p.click('.quotes button');
 await t.type('open chat');await p.waitForSelector('.say textarea');await wait(1200);
 play.reply='The sky is blue. The sea is green.';await p.fill('.say textarea','hi');await p.keyboard.press('Enter');await p.waitForFunction(()=>/sea is green/.test(document.querySelector('.told').innerText)&&document.querySelector('.say .stop').hidden,null,{timeout:20000});await wait(500);
 ok('it can be selected',await select('.told .page:not(:has(> blockquote > :not(blockquote)), :has(> details))','sea is green'));await comment('no, blue');
 ok('words of an answer',await mine()==='> sea is green\n(you wrote that)\n\nno, blue',await mine());
 await t.type('open plan.md');await t.idle();await t.type('open list.txt');await wait(1000);
 await select('.window .page h1 ~ ul','that');await comment();
 const both=async()=>p.evaluate(()=>{const e=[...document.querySelectorAll('pre.text')].at(-1).firstChild;getSelection().setBaseAndExtent(e,8,e,13);});
 await both();await comment('swap these');
 ok('several, of files, with their lines',await mine()==='> that\n("plan.md", line 5)\n\n> two\n> f\n("list.txt", lines 3 to 4)\n\nswap these',await mine());
 ok('they go with the message',!await p.locator('.quotes p').count());
 await t.type('edit list.txt');await p.waitForSelector('.editor textarea');await wait(500);
 await p.evaluate(()=>{const e=document.querySelector('.editor textarea');e.focus();e.setSelectionRange(4,7);});await comment();
 ok('of a text that is edited',(await p.locator('.quotes p span').innerText())==='two');
 await p.click('.quotes button');ok('one is left out again',!await p.locator('.quotes:not([hidden])').count());
 await t.type('echo sk-or-v1-0123456789abcdef hello');await t.idle();await select('.term','sk-or-v1-0123456789abcdef hello');await comment('what is this');
 ok('a key in a terminal does not go along',/hello/.test(await mine())&&!/0123456789/.test(await mine())&&/in the terminal of window \w+/.test(await mine()),await mine());
 const sent=async line=>{await t.type(line);await t.idle();for(let i=0;i<60&&(await p.evaluate(()=>!document.querySelector('.say .stop').hidden)||i<5);i++)await wait(100);await wait(300);return mine();};
 let got=await sent("printf 'one\\ntwo sk-or-v1-0123456789abcdef\\n' | comment why is this");ok('a line of the shell comments on what it prints',/^> one\n> two .*\n\(what went into comment by the line `printf .*\)\n\nwhy is this$/.test(got)&&!/0123456789/.test(got),got);
 got=await sent('comment shorter, please < plan.md');ok('and on a file',/^> # Plan\n[^]*shorter, please$/.test(got),got);
 await t.type('comment what; echo status $?');await t.idle();ok('but not on nothing',/LINE \| comment[^]*status 1/.test(await t.text()),(await t.text()).slice(-300));
 // What waits for the next message stays, and so does the caret.
 await select('.window .page h1 ~ ul','that');await comment();got=await sent('seq 1 90000 | comment how many');ok('a long text in part, alone',/^> 1\n[^]* …[^]*> 90000\n/.test(got)&&got.length<20000&&!/plan\.md/.test(got),got.slice(0,200)+got.length);
 ok('the words that waited still wait',await p.locator('.quotes p span').innerText()==='that');ok('the caret stays in the terminal',await p.evaluate(()=>!!document.activeElement.closest('.term')));await p.click('.quotes button');
 await t.type('open files');await p.waitForSelector('.window .ui-rows, .window[class*=apps], .window .body');await wait(1500);
 if(await select('.window:last-of-type .body','plan.md')){await comment('this one');ok('words of an app',/in window \w+, "Files"/.test(await mine()),await mine());}else ok('words of an app',false);
 const model=await p.evaluate(()=>getSelection().isCollapsed);ok('the selection is gone',model);
 await t.ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
