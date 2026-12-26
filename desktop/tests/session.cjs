// The talk of a window as files, /dev/windows/ID/session and in, with a model that is played (agent.cjs). Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs'),assert=require('assert');
(async()=>{
  const t=await start(require('./lib.cjs').dir+'/session'),{p,ctx,play,said}=t,line=async words=>{await p.locator('.live textarea').first().focus();const was=(await t.text()).length;await t.type(words);await t.idle(20000);return (await t.text()).slice(was+words.length);};
  const chat=()=>p.evaluate(()=>tab.desk.windows().find(w=>w.chat&&!w.terminal)?.id),mine=()=>p.locator('.talk .mine').allInnerTexts(),rest=async n=>{await p.waitForFunction(n=>{const w=tab.desk.windows().find(w=>w.chat&&!w.terminal);return w.chat.session.lines.length>=n&&!w.chat.busy;},n,{timeout:20000});};
  const rows=text=>text.split('\n').filter(one=>one.startsWith('{')).map(one=>JSON.parse(one));
  await t.type('open chat');await p.waitForSelector('.say textarea');await p.waitForTimeout(1500);const id=await chat(),main=await p.evaluate(()=>tab.desk.windows().find(w=>w.terminal).id);
  assert.match(await line(`ls /dev/windows/${id}`),/body\s+ctl\s+in\s+session\s+settings/);assert.match(await line(`ls /dev/windows/${main}`),/body\s+ctl\s+settings/);
  // What a line of the terminal writes there is one message, which says so.
  play.reply='The first answer';await line(`(echo one; echo two) > /dev/windows/${id}/in`);await rest(4);
  assert.deepEqual(await mine(),['From a line in a terminal:\n\none\ntwo']);
  // It is there for whoever reads, and what comes next comes to who still does.
  await line(`cat /dev/windows/${id}/session > read.txt &`);await p.waitForTimeout(800);
  const read=async(name='read.txt')=>rows(await p.evaluate(async name=>{await tab.kernel.saving;return new TextDecoder().decode(await tab.kernel.bytes(name)??new Uint8Array());},name));
  await line(`head -n 2 /dev/windows/${id}/session > two.txt`);const first=await read('two.txt');assert.deepEqual(first.map(one=>[one.type,one.message.role]),[['message','user'],['message','assistant']]);assert(first.every(one=>one.at)&&first[1].model);
  play.reply='The second answer';await p.fill('.say textarea','three');await p.keyboard.press('Enter');await rest(8);await p.waitForTimeout(1500);
  // A program of the person's is named as who says it, and an app or an agent is.
  await line(`cosmic -e 'local f = require("cosmic.fs").open_write("/dev/windows/${id}/in")! f:write("from a program")! local _, _ = f:close()'`);await rest(12);
  assert.match((await mine()).at(-1),/^From a program, .*cosmic -e .*:\s+from a program$/s);
  for(const [words,why] of [[`cat /dev/windows/${id}/in`,/only written/],[`echo x > /dev/windows/${id}/session`,/only read/]])assert.match(await line(words),why);
  // It ends as the window closes, and that of a closed one is read from what it kept.
  await p.evaluate(id=>tab.desk.windows().find(w=>w.id===id).shut(),id);await t.idle();await p.waitForTimeout(1500);
  const all=await read();assert.deepEqual(all.map(one=>one.message.role),Array(6).fill(['user','assistant']).flat());
  assert.match(await line(`ls /dev/windows/${id}`),/body\s+ctl\s+session\s+settings/);
  assert.match(await line(`grep -c '"type":' /dev/windows/${id}/session`),/12/);
  await line(`cat /dev/windows/${id}/session > read.txt`);assert.deepEqual((await read()).map(({message,at})=>[JSON.stringify(message),at]),all.map(({message,at})=>[JSON.stringify(message),at]));
  // The page read anew has the same.
  await line(`open ${id}`);await p.waitForSelector('.talk .mine');await rest(12);await line(`head -n 12 /dev/windows/${id}/session > all.txt`);assert.equal((await read('all.txt')).length,12);
  console.log('ok');await ctx.close();
})().catch(error=>{console.error(error);process.exit(1);});
