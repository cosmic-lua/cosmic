// The times in a Markdown file: how long ago each was, whole on a press, and on as the clock goes; a text that is no time stays.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/times';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();
const {relative}=await import('../../cmd/cosmic/static/desktop/times.js'),M=6e4,H=60*M,D=24*H;
for(const [ms,says] of [[0,'now'],[59e3,'now'],[M,'1m ago'],[62*M,'1h2m ago'],[H,'1h ago'],[3*D+5*M,'3d ago'],[3*D+4*H,'3d4h ago'],[400*D,'1y1mo ago'],[728*D,'1y11mo ago'],[-2*H,'in 2h']])assert.equal(relative(1e12-ms,1e12),says);
const at=ms=>new Date(Date.now()-ms).toISOString();
await p.evaluate(text=>tab.kernel.write('log.md',new TextEncoder().encode(text)),`# Log\n\nIt ran *${at(62*M)}* and 2026-13-45T00:00:00Z, 2026-02-30T00:00:00Z, \`${at(M)}\`.\n\n---\n\nThen ${at(3*D+4*H)}.\n`);
await t.type('open log.md');const page=p.locator('.window .page'),when=page.locator('time button.when');await when.first().waitFor();
assert.deepEqual(await when.allTextContents(),['1h2m ago','3d4h ago']);assert.match(await page.innerText(),/and 2026-13-45T00:00:00Z, 2026-02-30T00:00:00Z, \d{4}-/);
const whole=await when.first().getAttribute('title');assert.match(whole,/20\d\d/);await when.first().click();assert.equal(await when.first().textContent(),whole);await when.first().click();assert.equal(await when.first().textContent(),'1h2m ago');
await p.evaluate(()=>{const now=Date.now;Date.now=()=>now()+36e5;});await p.waitForFunction(()=>document.querySelector('button.when').textContent==='2h2m ago',null,{timeout:25000});
if(process.env.SHOT)await p.locator('.window.front').screenshot({path:process.env.SHOT});
console.log('passed');process.exit(0);})().catch(error=>{console.error(error);process.exit(1);});
