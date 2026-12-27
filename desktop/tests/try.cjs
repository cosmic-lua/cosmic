// run.mjs: parts 2
// The examples of the pages to read: each runs in the desktop, "Try it" opens one in an editor, and a second tab hands it to the desktop that is open.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert'),URL0=(process.env.URL??'http://localhost:8090/').replace(/\/$/,'');(async()=>{const part=Number(process.env.PART??0),d=process.env.PROF??L.dir+'/try';fs.rmSync(d,{recursive:true,force:true});
const t=await L.open(d),there=()=>t.p.evaluate(()=>[...document.querySelectorAll('.window h2')].map(one=>one.textContent)),files=()=>t.p.evaluate(()=>tab.cosmic('files').then(({files})=>files.map(file=>file.path)));await t.idle();
const opens=async name=>{await t.p.waitForFunction(name=>[...document.querySelectorAll('.window')].some(one=>one.querySelector('h2')?.textContent.includes(name)&&one.querySelector('textarea')?.value.includes('require("cosmic.')),name,{timeout:9000}).catch(async error=>{throw new Error(`${name} did not open: ${await there()}\n${error.message}`);});};
if(part!==2){
// From the page, in this tab: the address is the desktop's own again, and nothing is a file until the person runs it.
await t.p.goto(URL0+'/docs/cosmic.csv');await t.p.locator('a[href="/try/cosmic.csv.table"]').click();await t.idle();await opens('csv_table.tl');assert.equal(t.p.url(),URL0+'/');assert(!(await files()).includes('csv_table.tl'));
await t.p.getByRole('button',{name:'Run'}).dispatchEvent('click');await t.p.waitForFunction(()=>document.querySelector('.term').innerText.includes('csv: the record has 1 field, the header 2'));assert((await files()).includes('csv_table.tl'));
// Another tab has no desktop: the one that is open takes it, and what the person has under that name stays.
await t.p.evaluate(()=>tab.kernel.write('csv_tsv.tl',new TextEncoder().encode('local mine = require("cosmic.csv") -- mine\n')));
const p=await t.ctx.newPage();await p.goto(URL0+'/docs/cosmic.csv');
for(const name of ['decode','tsv']){await p.locator(`a[href="/try/cosmic.csv.${name}"]`).click();await p.getByText('It is in your other tab').waitFor();await opens(`csv_${name}.tl`);await p.locator('#act').click();await p.waitForURL('**/docs/cosmic.csv');}
assert((await t.p.evaluate(()=>[...document.querySelectorAll('textarea')].map(one=>one.value))).some(text=>text.endsWith('-- mine\n')));
await p.goto(URL0+'/try/none.such');await p.getByText('there is no example none.such').waitFor();
// What a link brings comes before the example, and a second tab does not lose it.
const code='#invite='+'a'.repeat(25);await p.goto(URL0+'/try/cosmic.csv.lines'+code);await p.getByText('Open in another tab').first().waitFor();await p.close();assert(!(await there()).some(one=>one.includes('csv_lines')));
await t.p.goto(URL0+'/try/cosmic.csv.lines'+code);await t.idle();await t.p.locator('.window h2',{hasText:'Keep your desktop'}).waitFor();assert(!(await there()).some(one=>one.includes('csv_lines')));
await t.p.goto(URL0+'/try/none.such');await t.p.getByText('there is no example none.such').first().waitFor();await t.idle();
}
// All of them, in two parts of about 90 s, or in one with no PART. A new one that a browser cannot run belongs in HOST of cmd/cosmic/docs_book.tl.
const lies=__dirname+'/../out/pages/text/try/',all=fs.readdirSync(lies);assert(all.length>400,`${all.length} examples`);
const mine=all.filter((name,i)=>!part||i%2===part-1);
await t.p.evaluate(async all=>{for(const[name,text]of all)await tab.kernel.write('all/'+name,new TextEncoder().encode(text));},mine.map(name=>[name.replace(/\.txt$/,'.tl'),fs.readFileSync(lies+name,'utf8')]));
const said=await t.run('cd all; for one in *.tl; do cosmic $one > out 2>&1 < /dev/null || { echo "BAD $one"; tail -n 3 out; }; done; echo ran $(ls *.tl | wc -l)',240000);
assert(said.includes(`\nran ${mine.length}\n`)&&!said.includes('\nBAD '),said);await t.ctx.close();process.exit(0);})().catch(error=>{console.error(error);process.exit(1);});
