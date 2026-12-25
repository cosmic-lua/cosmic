// What is out of sight in a terminal or a talk is not laid out: a line costs the same in a full one, whoever reads the end stays there, and nothing is lost.
const L=require('./lib.cjs'),fs=require('fs'),assert=require('assert');(async()=>{const d=L.dir+'/sight';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();await p.waitForTimeout(1500);
await t.type('open chat');await p.waitForSelector('.say textarea');await p.waitForTimeout(800);
const got=await p.evaluate(async()=>{
 const T=tab.front(),chat=tab.desk.windows().find(w=>w.chat&&!w.terminal).chat,bad=[],frames=async n=>{while(n--)await new Promise(done=>requestAnimationFrame(done));};
 const gap=node=>node.scrollHeight-node.scrollTop-node.clientHeight;let seed=5;const rnd=n=>(seed=(seed*1103515245+12345)&0x7fffffff)%n;
 const lines=n=>Array.from({length:n},(_,i)=>`l${i} \x1b[34m${'w'.repeat(rnd(5)?9:rnd(500))}\x1b[0m\n`).join(''),message=(name,n)=>Object.assign(document.createElement('div'),{className:name,textContent:'word '.repeat(n)});
 for(let i=0;i<60;i++){
  if(rnd(2)){T.node.scrollTop=rnd(T.node.scrollHeight);chat.log.scrollTop=rnd(chat.log.scrollHeight);await frames(rnd(4));chat.down();}
  if(!rnd(6))for(const {node} of tab.desk.windows())node.style.width=400+rnd(400)+'px';
  T.print(lines(rnd(3)?rnd(5)+1:rnd(400)));for(let n=rnd(8);n>=0;n--)chat.add(message(n%2?'mine':'theirs page',rnd(300)));
  await frames(5);if(gap(T.node)>1||gap(chat.log)>1)bad.push([i,gap(T.node),gap(chat.log)]);}
 T.print(Array.from({length:9000},(_,i)=>`\x1b[34mfile-${i}\x1b[0m some words of a line that is long enough\n`).join(''));await frames(3);
 const all=T.text(),took=[];for(let i=0;i<40;i++){const from=performance.now();T.print('one more\n');took.push(performance.now()-from);}
 // Someone who reads further up stays where they are as a message comes.
 chat.log.scrollTop=300;await frames(4);const {top}=chat.log.getBoundingClientRect(),read=[...chat.log.children].find(one=>one.getBoundingClientRect().bottom>top+20),was=read.getBoundingClientRect().top;chat.add(message('theirs page',200));await frames(4);const stays=Math.abs(read.getBoundingClientRect().top-was)<2;
 // What is opened at the end stays where it was clicked, also as more comes.
 const opened=async(node,down,more)=>{const one=Object.assign(document.createElement('details'),{innerHTML:'<summary>what ran</summary>'+'<p>row</p>'.repeat(60)});more(one);down();await frames(4);const row=one.firstChild,at=row.getBoundingClientRect().top;row.click();await frames(4);const next=message('theirs page',30);more(next);await frames(4);return Math.abs(row.getBoundingClientRect().top-at)<2;};
 const opens=[await opened(chat.log,()=>chat.down(),one=>chat.add(one)),await opened(T.node,()=>T.down(),one=>T.out.append(one))];
 const says=await tab.desk.windows().find(w=>w.chat===chat).says();
 return {bad,opens,most:all.length,last:all.includes('file-8999')&&!all.includes('file-0 '),line:took.sort((a,b)=>a-b)[20],stays,words:says.text.split('word').length-1===chat.log.textContent.split('word').length-1};});
console.log(JSON.stringify(got));assert.deepEqual(got.bad,[]);assert(got.last&&got.most>3e5&&got.most<5e5,'the end is kept');assert(got.line<8,`a line took ${got.line} ms`);assert.deepEqual(got.opens,[true,true],'what is opened moves');assert(got.stays,'the one who reads is moved');assert(got.words,'words are lost');
await t.ctx.close();})().catch(error=>{console.log(error);process.exit(1);});
