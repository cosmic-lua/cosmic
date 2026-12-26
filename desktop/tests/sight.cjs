// What is out of sight in a terminal is not laid out: a line costs the same in a full one, whoever reads the end stays there, and nothing is lost.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/sight';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();await p.waitForTimeout(1500);
const got=await p.evaluate(async()=>{
 const T=tab.front(),bad=[],frames=async n=>{while(n--)await new Promise(done=>requestAnimationFrame(done));};
 const gap=node=>node.scrollHeight-node.scrollTop-node.clientHeight;let seed=5;const rnd=n=>(seed=(seed*1103515245+12345)&0x7fffffff)%n;
 const lines=n=>Array.from({length:n},(_,i)=>`l${i} \x1b[34m${'w'.repeat(rnd(5)?9:rnd(500))}\x1b[0m\n`).join('');
 for(let i=0;i<60;i++){
  if(rnd(2)){T.node.scrollTop=rnd(T.node.scrollHeight);await frames(rnd(4));T.down();}
  if(!rnd(6))for(const {node} of tab.desk.windows())node.style.width=400+rnd(400)+'px';
  T.print(lines(rnd(3)?rnd(5)+1:rnd(400)));
  await frames(5);if(gap(T.node)>1)bad.push([i,gap(T.node)]);}
 T.print(Array.from({length:9000},(_,i)=>`\x1b[34mfile-${i}\x1b[0m some words of a line that is long enough\n`).join(''));await frames(3);
 const all=T.text(),took=[];for(let i=0;i<40;i++){const from=performance.now();T.print('one more\n');took.push(performance.now()-from);}
 // What is opened at the end stays where it was clicked, also as more comes.
 const opened=async(node,down,more)=>{const one=Object.assign(document.createElement('details'),{innerHTML:'<summary>what ran</summary>'+'<p>row</p>'.repeat(60)});more(one);down();await frames(4);const row=one.firstChild,at=row.getBoundingClientRect().top;row.click();await frames(4);more(Object.assign(document.createElement('div'),{textContent:'word '.repeat(30)}));await frames(4);return Math.abs(row.getBoundingClientRect().top-at)<2;};
 const opens=await opened(T.node,()=>T.down(),one=>T.out.append(one));
 return {bad,opens,most:all.length,last:all.includes('file-8999')&&!all.includes('file-0 '),line:took.sort((a,b)=>a-b)[20]};});
console.log(JSON.stringify(got));assert.deepEqual(got.bad,[]);assert(got.last&&got.most>3e5&&got.most<5e5,'the end is kept');assert(got.line<8,`a line took ${got.line} ms`);assert(got.opens,'what is opened moves');
await t.ctx.close();})().catch(error=>{console.log(error);process.exit(1);});
