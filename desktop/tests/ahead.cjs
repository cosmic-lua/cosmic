// What is typed while a command runs: what the command does not read is the next line of the shell, or of its script.
const assert = require('node:assert/strict'), L = require('./lib.cjs');
(async () => {
  const t = await L.open(L.dir + '/ahead'), {p} = t;
  await t.idle();
  const does = async (lines, last, wanted) => {
    const before = (await t.text()).length;
    for (const line of lines) await t.type(line);
    await p.waitForFunction(([at, last]) => document.querySelector('.term').innerText.trimEnd().includes(last, at), [before, last], {timeout: 15000}).catch(() => {});
    await t.idle();
    const got = (await t.text()).slice(before);
    assert.match(got, wanted, lines.join(' | '));
    console.log('ok   ' + lines.join(' | '));
  };
  await does(['open files', 'echo A1'], 'A1\n\n~', /\n(~ \$ )?A1\n/);
  // Where a line is drawn that is typed just as the prompt comes back, before or after it, is as it falls at any terminal.
  await does(['cosmic --version', 'echo B1', 'echo B2'], '\nB2\n', /\n(~ \$ )?B1\n[^]*\n(~ \$ )?B2\n/);
  await does(['sleep 1', 'echo C1'], '\nC1\n', /\$ echo C1\nC1\n/);
  await does(['cosmic repl', 'print(6*7)', 'exit()', 'echo D1'], '\nD1\n', /42\n[^]*\$ echo D1\nD1\n/);
  await t.run("printf 'cosmic --version\\nread x\\necho \"<$x>\"\\n' > r.sh");
  await does(['sh r.sh', 'hello'], '<hello>', /<hello>\n/);
  // What a shell in a shell does not read is the outer one's.
  await does([`cosmic sh -c 'cosmic sh -c "read x; echo in \\$x"; read y; echo out $y'`, 'one', 'two'], 'out two', /in one\n[^]*out two\n/);
  // A file of commands runs with and without the line that names a program for it.
  await t.run("printf '#!/bin/sh\\necho \"[$1]\"\\n' > s.sh");
  await does(['./s.sh a'], '[a]', /\[a\]\n/); await t.run('chmod +x s.sh'); await does(['./s.sh b'], '[b]', /\[b\]\n/);
  // One that nobody reads any more ends, and one whose output cannot be kept.
  await does(["cosmic sh -c 'while :; do echo y; done' | head -1; echo F1"], '\nF1\n', /y\nF1\n/);
  await does(['cosmic --version >> /cosmic.db; echo G1'], '\nG1\n', /\nG1\n/);
  await does(['cosmic help | head -1', 'echo H1'], 'H1\n\n~', /\n(~ \$ )?H1\n/);
  await does(['/bin/edit'], 'usage: edit', /\nusage: edit FILE/);
  await does(['echo piped | cosmic --version', 'echo E1'], '\nE1\n', /\$ echo E1\nE1\n/);
  await does(["printf 'a\\nb\\n' | while read x; do cosmic --version; echo \"<$x>\"; done"], '<b>', /<a>\n[^]*<b>\n/);
  // A command of the tab that asks for nothing leaves the next line alone.
  await does(['cosmic desktop status', 'echo S1'], '\nS1\n', /\$ echo S1\nS1\n/);
  // But a key that is typed before its question is run by no one, wherever it goes.
  await t.type('cosmic agent key anthropic'); await t.type('echo sk-ant-early'); await p.waitForTimeout(3000);
  await p.keyboard.press('Control+c'); await t.idle(); await t.type('echo end'); await p.waitForTimeout(500);
  assert.doesNotMatch(await t.text(), /\nsk-ant-early\n/); assert.match(await t.text(), /\nend\n/); console.log('ok   a key before its question');
  // Both at once, as a paste gives them: what comes after the prompt is back is the shell's.
  await p.evaluate(lines => { const {terminal} = tab.desk.windows().find(w => w.terminal); terminal.queue.push(...lines); terminal.next(); }, ['cosmic agent key anthropc', 'echo sk-ant-early']);
  await p.waitForTimeout(1500); await t.idle();
  assert.doesNotMatch(await t.text(), /\nsk-ant-early\n/);
  console.log('ok   nor one that is typed after a wrong name');
  await t.ctx.close(); console.log('PASS');
})().catch(error => { console.log(error); process.exit(1); });
