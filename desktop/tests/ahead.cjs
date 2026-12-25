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
  await does(['open files', 'echo A1'], '\nA1\n', /\$ echo A1\nA1\n/);
  await does(['cosmic --version', 'echo B1', 'echo B2'], '\nB2\n', /\$ echo B1\nB1\n~ \$ echo B2\nB2\n/);
  await does(['sleep 1', 'echo C1'], '\nC1\n', /\$ echo C1\nC1\n/);
  await does(['cosmic repl', 'print(6*7)', 'exit()', 'echo D1'], '\nD1\n', /42\n[^]*\$ echo D1\nD1\n/);
  await t.run("printf 'cosmic --version\\nread x\\necho \"<$x>\"\\n' > r.sh");
  await does(['sh r.sh', 'hello'], '<hello>', /<hello>\n/);
  await does(['echo piped | cosmic --version', 'echo E1'], '\nE1\n', /\$ echo E1\nE1\n/);
  await t.ctx.close(); console.log('PASS');
})().catch(error => { console.log(error); process.exit(1); });
