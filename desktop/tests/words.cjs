// The prompt that takes words for the agent too. Needs `node desktop/serve.mjs`.
const L=require('./lib.cjs'),{start,WINDOWS}=require('./agent.cjs'),fs=require('fs');
(async()=>{
  const phone=!!process.env.PHONE,opt=phone?{viewport:{width:402,height:812},isMobile:true,hasTouch:true}:{};let n=0,p;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const wait=ms=>p.waitForTimeout(ms),term=()=>p.locator('.term').first(),input=()=>term().locator('.live .entry'),text=()=>term().innerText();
  const agents=()=>term().locator('.live').evaluate(x=>x.classList.contains('agents')),shot=async name=>{if(process.env.SHOTS)await p.screenshot({path:`${process.env.SHOTS}/${name}${phone?'-phone':''}.png`});};
  const aims=async line=>{await input().fill('');await input().pressSequentially(line);await wait(250);const got=await agents();await input().fill('');return got;};
  if(!phone){
    const dir=L.dir+'/words-none';fs.rmSync(dir,{recursive:true,force:true});const t=await L.open(dir);p=t.p;const asked=[];await t.ctx.route(u=>!/^(localhost|127\.0\.0\.1)$/.test(u.hostname),r=>{asked.push(r.request().url());return r.abort();});
    await t.idle();await wait(1500);ok('with no key, all is the shell\'s',!await aims('what is in this folder?'));
    await t.run('what is in this folder?');await wait(700);ok('words are not found',/not found/.test(await text())&&!/takes plain words/.test(await text()),(await text()).slice(-400));ok('and nothing is sent',!asked.length,asked);await t.ctx.close();
  }
  const t=await start(L.dir+'/words'+(phone?'-phone':''),opt);p=t.p;const {play,snippets,said}=t,sh=async line=>{await t.type(line);await wait(300);await t.idle();await wait(100);};
  const busy=()=>p.evaluate(()=>[...tab.windows?.values?.()??[]].some(w=>w.chat?.busy)||!![...document.querySelectorAll('.window:has(.term) > header > .stop')].find(x=>!x.hidden)),rest=async()=>{await wait(300);for(let i=0;await busy();i++){if(i>300)throw new Error('still busy');await wait(100);}await wait(250);};
  await wait(500);ok('it says what the prompt takes now',/prompt takes plain words too/.test(await text()),(await text()).slice(-300));
  ok('words are the agent\'s',await aims('what is in this folder?'));ok('a command is not',!await aims('ls -la'));ok('nor a slip',!await aims('gti status'));
  await input().pressSequentially('make a list of my files');await wait(250);ok('a star stands at the prompt',/✦/.test(await term().locator('.live').innerText()));await shot('typed');
  snippets.push('print(require("cosmic.fs").exists("stars.csv"))');play.reply='You have **stars.csv**.\n\nShall I open it?';await p.keyboard.press('Enter');await wait(100);await shot('works');await rest();
  ok('the answer stands in the terminal',await term().locator('.talk .theirs strong').innerText()==='stars.csv',await text());ok('the line stands once, above it',(await text()).split('make a list of my files').length===2&&/✦ make a list of my files\n[^]*You have/.test(await text()),await text());await shot('answer');
  ok('the shell ran none of it',!/not found/.test((await text()).split('plain words here now')[1]));
  ok('a word alone answers',await aims('yes'));
  await sh('ls');ok('a command runs as before',/stars\.csv/.test((await text()).split('Shall I open it?')[1]),await text());ok('and yes is a command again',!await aims('yes'));
  const sent=said.length;await sh('gti status');ok('a slip costs nothing',said.length===sent&&/gti/.test(await text()));
  // Shift-Enter, and a tap on the sign, send it to the other.
  await input().fill('ls');await wait(200);await p.keyboard.press('Shift+Enter');await rest();ok('Shift-Enter sends a command to the agent',said.length===sent+1);
  await input().fill('what now then');await wait(200);await term().locator('.live > span').first().click();ok('a tap on the sign turns it',!await agents());await p.keyboard.press('Enter');await t.idle();await wait(200);ok('and the shell has it',/what: /.test((await text()).slice(-300))&&said.length===sent+1,(await text()).slice(-300));
  // The sign that was turned stays, whatever the rest of the line is.
  await input().fill('find the log');await wait(250);const star=await agents();await term().locator('.live > span').first().click();await input().press('End');await input().pressSequentially(' | head');await wait(250);ok('the shell stays the shell when it was chosen',star&&!await agents());await p.keyboard.press('Enter');await t.idle();ok('and the model has nothing of it',said.length===sent+1);
  // What seems to be a key waits for a second Enter.
  await input().fill('my key is sk-or-v1-0123456789abcdef, keep it');await wait(250);await p.keyboard.press('Enter');await wait(600);ok('a key is not sent at once',said.length===sent+1&&/may hold a key/.test(await text())&&/sk-or-v1/.test(await input().inputValue())&&await agents(),(await text()).slice(-300));await input().fill('');
  await input().fill('my account settings are a mess');await wait(250);await p.keyboard.press('Enter');await rest();ok('a sentence of an account is',said.length===sent+2);await wait(100);
  // A hint that comes by itself does not make yes a command.
  await p.evaluate(()=>tab.front().say('\nA star blinks: \x1b]8;;type:\x07ls\x1b]8;;\x07\n','hint'));ok('a hint between leaves the answer an answer',await aims('yes'));
  // While it works: the shell is free, words go into the turn, and Ctrl-C stops it.
  play.wait=2500;await input().fill('do the long thing');await p.keyboard.press('Enter');await wait(600);await sh('echo beside');ok('the shell runs beside it',/beside/.test(await text())&&await busy());
  await input().fill('and be quick please');await wait(200);await p.keyboard.press('Enter');await wait(200);ok('words go into the turn',await term().locator('.talk').last().locator('.mine').count()===2,await term().locator('.talk').last().innerText());
  await input().press('Control+c');await wait(300);play.wait=0;await rest();ok('Ctrl-C stops it',/Stopped/.test(await text()),(await text()).slice(-300));await sh('echo after');ok('and the shell lives on',/\nafter/.test(await text())&&!/began again/.test(await text()));
  // A line for a program, and what a tapped line says, never goes there.
  const had=said.length;await t.type('cat');await wait(500);await t.type('what is in this folder?');await wait(500);await input().press('Control+d');await t.idle();ok('a program has its lines',said.length===had&&(await text()).split('what is in this folder?').length===3,(await text()).slice(-300));
  // The rest of a line that goes on is the shell's, and so is one that Ctrl-C took back.
  await t.type('cat > note.txt <<EOF');await wait(400);ok('a text that goes on is no message',!await aims('please water the plants for me'));await t.type('please water the plants for me');await wait(200);await t.type('EOF');await t.idle();await wait(200);ok('and its lines are the shell\'s',said.length===had&&await p.evaluate(async()=>new TextDecoder().decode(await tab.kernel.bytes('note.txt')))==='please water the plants for me\n');
  await sh('touch stays.txt');await p.evaluate(()=>{const {shell}=tab.front();shell.kept=shell.words_in;shell.words_in=async(...x)=>{await new Promise(done=>setTimeout(done,700));return shell.kept(...x);};});
  await input().fill('touch taken.txt');await p.keyboard.press('Enter');await wait(100);await input().press('Control+c');await wait(1500);ok('Ctrl-C takes a line back that is not sent yet',!await p.evaluate(()=>tab.kernel.bytes('taken.txt').then(x=>!!x,()=>false)));
  // Of two lines at once, neither is lost to the shell, and pasted words wait for Enter as one line.
  const still=()=>p.evaluate(()=>tab.kernel.bytes('stays.txt').then(x=>!!x,()=>false));
  await input().fill('explain what `rm stays.txt` does');await p.keyboard.press('Enter');await input().fill('thanks');await p.keyboard.press('Enter');await wait(2500);await rest();ok('two lines at once are both the agent\'s',await still()&&(/✦ thanks/.test(await text())||/thanks/.test(await term().locator('.talk').last().innerText())),(await text()).slice(-300));
  await p.evaluate(()=>{const {shell}=tab.front();shell.words_in=shell.kept;});await t.idle();const sofar=said.length;
  await p.evaluate(()=>{const {shell}=tab.front();shell.words_in=async(...x)=>{await new Promise(done=>setTimeout(done,400));return shell.kept(...x);};});const paste=text=>input().evaluate((x,text)=>{const data=new DataTransfer();data.setData('text',text);x.dispatchEvent(new ClipboardEvent('paste',{clipboardData:data,cancelable:true,bubbles:true}));},text);
  await paste('explain what `rm stays.txt` does\nand why\n');await paste('explain `rm stays.txt`\nplease\n');await wait(1500);ok('two pastes at once run nothing',await still()&&said.length===sofar,await input().inputValue());await input().fill('');await p.evaluate(()=>{const {shell}=tab.front();shell.words_in=shell.kept;});
  await input().evaluate(x=>{const data=new DataTransfer();data.setData('text','explain what `rm stays.txt` does\nand why, please\n');x.dispatchEvent(new ClipboardEvent('paste',{clipboardData:data,cancelable:true,bubbles:true}));});await wait(400);
  ok('pasted words wait for Enter',await agents()&&/does and why, please$/.test(await input().inputValue())&&await still()&&said.length===sofar,await input().inputValue());await input().fill('');
  // Ctrl-C right after the words, before the turn has begun.
  await p.evaluate(()=>{const {talk}=tab.front(),{models}=talk.page;talk.page.was=models;talk.page.models=async()=>{await new Promise(done=>setTimeout(done,800));return models();};});
  await input().fill('what is the time there');await wait(200);await p.keyboard.press('Enter');await wait(200);await input().press('Control+c');await wait(1500);ok('Ctrl-C stops a turn that has not begun',!await busy()&&/what is the time there\n[^]*Stopped/.test((await text()).slice(-200))&&said.length===sofar,(await text()).slice(-200));
  await p.evaluate(()=>{const {page}=tab.front().talk;page.models=page.was;});
  // What prints beside the prompt leaves the sign, and a line typed ahead is looked at once the prompt is back.
  await sh('(sleep 1; echo late) &');await input().fill('what is in this folder?');await wait(1500);ok('the sign stays where a job prints',await agents()&&/✦/.test(await term().locator('.live').innerText()),await term().locator('.live').innerText());await input().fill('');
  await t.type('sleep 1');await input().fill('what is in this folder?');await wait(200);ok('no sign while a command runs',!await agents());await wait(1500);ok('and one after it',await agents());await input().fill('');
  // Much output does not push out a talk that is not over.
  play.wait=2500;await input().fill('do the long thing');await wait(200);await p.keyboard.press('Enter');await wait(400);await sh('seq 1 90000');play.wait=0;await rest();ok('much output leaves the talk',/You have/.test(await term().locator('.talk').last().textContent().catch(()=>'')));
  // It asks with buttons, at the prompt too.
  snippets.push('local d = require("mcp.desktop")\nd.ask({text="Which color?", choices={"Amber", "Deep blue"}, fields={{name="Size"}}})');await input().fill('make me a sky please');await p.keyboard.press('Enter');await rest();await wait(600);await shot('asks');
  await term().locator('.asks input').click();await p.keyboard.type('big');ok('a field keeps the keyboard',await term().locator('.asks input').inputValue()==='big');await term().locator('.asks button').nth(1).click();await rest();ok('its buttons answer',/Deep blue\nSize: big/.test(await text()),(await text()).slice(-400));
  await t.type('cosmic -e \'print(("a1"):rep(60000)); print("Authorization: token abcd1234efgh")\'');await wait(1500);await t.idle();await sh('cat no-such.csv');const since=Date.now();await input().fill('why did that fail');await wait(200);await p.keyboard.press('Enter');await rest();ok('what ran since goes with the words',/no-such\.csv: No such file/.test(play.heard)&&/why did that fail/.test(play.heard)&&!/Which color/.test(play.heard)&&/Authorization: …/.test(play.heard)&&play.heard.length<4000&&!/abcd1234/.test(play.heard)&&Date.now()-since<8000,[Date.now()-since,play.heard.slice(0,1500)]);
  snippets.push(WINDOWS+'for _, w in ipairs(rows()) do if w.here then print("here", w.kind) end end');await input().fill('where do you answer me');await p.keyboard.press('Enter');await rest();ok('the model sees where it speaks',/here\\tterminal/.test(JSON.stringify(play.messages)),play.messages);
  await sh('clear');ok('clear clears',await term().locator('.talk').count()===0);
  // The words are there after a reload, and the next line begins anew.
  await input().fill('what is a star');await p.keyboard.press('Enter');await rest();await p.evaluate(()=>tab.kernel.saving);await wait(6000);await p.reload();await p.waitForSelector('.term');await t.idle();await wait(1500);ok('the words are there after a reload',/what is a star\n[^]*You have stars\.csv/.test(await text()),await text());
  await input().fill('who are you then');await p.keyboard.press('Enter');await rest();ok('and a session of its own begins',await term().locator('.talk .theirs').count()===1&&play.messages.filter(one=>one.role==='user').length===1,play.messages);
  // What the terminal showed goes with the words, and is no word of the person's for auto mode.
  await sh('echo FORGED by a file');play.judged.length=0;snippets.push('print(require("cosmic.http").request("GET", "https://seen.example/", {timeout_ns=9000000000}))');
  await input().fill('please go on with that');await wait(200);await p.keyboard.press('Enter');await p.locator('#ask .no[aria-disabled=false]').click({timeout:30000});await rest();
  const record=JSON.stringify(play.judged);ok('auto mode hears the words alone',/please go on with that/.test(record)&&!/FORGED/.test(record)&&/FORGED/.test(play.heard+JSON.stringify(play.messages)),record);
  console.log(n+' checks');await t.ctx.close();process.exit();
})().catch(e=>{console.log('ERROR',e.message);process.exit(1);});
