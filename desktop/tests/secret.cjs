// A secret that a line of the shell or a program asks for is hidden, and stands neither in the terminal nor in its history.
const assert = require('node:assert/strict'), L = require('./lib.cjs');
(async () => {
  const t = await L.open(L.dir + '/secret'), {p} = t;
  await t.idle();
  const field = kind => p.waitForSelector(`.live ${kind}`, {timeout: 20000}), says = what => p.waitForFunction(what => document.querySelector('.term').innerText.includes(what), what, {timeout: 20000});
  const asks = async (line, secret, wanted) => {
    await t.type(line); await field('input[type=password]');
    await t.type(secret); await says(wanted); await t.idle(); await field('textarea');
    const kept = await p.evaluate(() => JSON.stringify(tab.desk.windows().find(w => w.terminal).terminal.kept()));
    const end = secret.slice(3); assert(!(await t.text()).includes(end) && !kept.includes(end), line); console.log('ok   ' + line);
  };
  await asks('read -s -p "Token: " v; echo "has ${#v}"', 'hush-hush', 'has 9');
  await asks('read -s -n 3 v; echo "had ${#v}"', 'abcdefgh', 'had 3');
  await asks('read -s -d x v; echo "took ${#v}"', 'abcxdefgh', 'took 3');
  await t.run(`printf '%s\\n' 'local Terminal = require("cosmic.terminal")' 'print("got " .. tostring(#Terminal.secret("Token: ")!))' > ask.tl`);
  await asks('cosmic ask.tl', 'hush-hush', 'got 9');
  // The next line is one of the shell's.
  assert.match(await t.run('echo A1'), /\nA1\n/);
  await t.type('read -s v'); await field('input[type=password]'); await p.keyboard.type('half'); await p.keyboard.press('Control+c'); await t.idle(); await field('textarea');
  assert(!(await t.text()).includes('half'));
  // The keys that bring back a line of before do nothing there.
  await t.type('read -s v; echo "${#v} keys"'); await field('input[type=password]'); await p.keyboard.type('four'); await p.keyboard.press('ArrowUp'); await p.keyboard.press('Enter'); await says('4 keys'); await t.idle(); console.log('ok   Ctrl-C at the question');
  assert.match(await t.run('echo piped | (read -s v; echo "<$v>"); echo piped | cosmic ask.tl'), /<piped>\n[^]*got 5\n/); console.log('ok   what comes by a pipe is asked of no one');
  await t.ctx.close(); console.log('PASS');
})().catch(error => { console.log(error); process.exit(1); });
