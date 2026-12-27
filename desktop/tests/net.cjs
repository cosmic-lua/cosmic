// run.mjs: by hand
// The tailnet as files, beside a tailscaled named gopeer, whose socket is PEER. AUTH is a key of that tailnet.
const L=require('./lib.cjs'),fs=require('fs'),net=require('net'),assert=require('assert'),{spawn}=require('child_process');
(async()=>{const d=L.dir+'/net';fs.rmSync(d,{recursive:true,force:true});const t=await L.open(d),{p}=t;await t.idle();
 let heard='';const far=net.createServer(conn=>{conn.on('error',()=>{});conn.write('hello from afar\n');conn.on('data',data=>{heard+=data;if(/bye/.test(data))conn.end('so long\n');});}).listen(9911,'127.0.0.1');
 // On no tailnet there is that to read, and nothing else.
 assert.match(await t.run('cat /net/status; ls /net'),/"joined":false[^]*\nstatus/);
 await t.lets('plain 127.0.0.1:8080');await t.type(`cosmic tailscale up --login-server http://127.0.0.1:8080 --control-key ${L.key()} --auth-key ${process.env.AUTH}`);await t.idle(20000);const [,address]=(await t.who()).split(/\s+/);
 assert((await t.run('cat /net/status')).includes(`"address":"${address}"`));assert.match(await t.run('ls /net/peers'),/gopeer/);
 assert.match(await t.run(`grep -l '"online":true' /net/peers/*/status`),/\/net\/peers\/gopeer\/status/);
 await p.evaluate(async()=>{for(const port of [9911,9])await tab.desk.hosts.add(`plain ${tab.kernel.peers.get('gopeer')}:${port}`);});
 // A connection is made by its opening: what is said is read to the end, and what is written arrives.
 assert.match(await t.run('echo bye > /net/peers/gopeer/tcp/9911; ls /net/peers/gopeer/tcp'),/\$ *$/);for(let i=0;i<50&&heard!=='bye\n';i++)await p.waitForTimeout(100);assert.equal(heard,'bye\n');
 assert.match(await t.run('{ read line; echo "it says $line"; echo bye >&3; cat; } 3<> /net/peers/gopeer/tcp/9911 <&3'),/it says hello from afar\n+so long/);
 assert.match(await t.run('cat /net/peers/gopeer/tcp/9; cat /net/peers/gopeer/tcp/70000; cat /net/peers/none/status'),/tcp\/9: .*(refused|reset)[^]*70000: No such file[^]*none\/status: No such file/i);
 // An agent asks.
 await t.run('cosmic desktop hosts forget'); const asks=line=>p.evaluate(line=>{const agent=tab.kernel.hand();self.done=agent.act('shell',{line}).then(got=>JSON.stringify(got),error=>error.message).finally(()=>agent.end());},line);
 await asks('cat /net/peers/gopeer/status; echo mine > /net/peers/gopeer/tcp/9911');await p.waitForSelector('#ask .no');assert.match(await p.locator('#ask').innerText(),/connect to gopeer:9911, which is 100\./);await p.click('#ask .no');assert.match(await p.evaluate(()=>done),/did not let/);assert(!heard.includes('mine'));
 await p.evaluate(()=>{for(const w of tab.desk.windows())if(w.agent)w.node.querySelector('.close').click();});
 // Listens once the person lets it, and the first that calls is read and answered.
 const calls=text=>new Promise(done=>{const kid=spawn(process.env.TAILSCALE,['--socket='+process.env.PEER,'nc',address,'8123']);let said='';kid.stdout.on('data',data=>{said+=data;});kid.on('close',()=>done(said));kid.stdin.write(text);setTimeout(()=>kid.stdin.end(),1500);});
 await t.type('cat /net/listen/8123');await p.waitForSelector('#ask .yes');assert.match(await p.locator('#ask').innerText(),/listen on port 8123/);await p.click('#ask .yes');await p.waitForTimeout(500);await calls('good evening\n');await p.waitForTimeout(500);assert.match(await t.text(),/good evening\n/);
 await t.type('echo answered > /net/listen/8123');await p.waitForTimeout(700);assert.match(await t.text(),/\$ echo answered > \/net\/listen\/8123\s*$/,'it waits for a call');assert.equal(await calls(''),'answered\n');await p.waitForTimeout(300);
 // Ctrl-C ends the wait, and the port is free again.
 await t.type('cat /net/listen/8123');await p.waitForTimeout(500);await p.keyboard.press('Control+c');await p.waitForTimeout(500);await t.type('cat /net/listen/8123');await p.waitForTimeout(500);await calls('again\n');await p.waitForTimeout(500);assert.match(await t.text(),/again\n/);
 // It ends a line that waits to write as well, and with it the question that such a line waits for.
 await t.type('echo lost > /net/listen/8123');await p.waitForTimeout(500);await p.keyboard.press('Control+c');await p.waitForTimeout(500);await t.type('echo here $((3+4))');await p.waitForTimeout(500);assert.match(await t.text(),/here 7/);
 await t.type('cat /net/listen/8124');await p.waitForSelector('#ask .yes');await p.keyboard.press('Control+c');await p.waitForSelector('#ask .yes',{state:'hidden'});await p.waitForTimeout(300);await t.type('echo here $((4+4))');await p.waitForTimeout(500);assert.match(await t.text(),/here 8/);
 // One Ctrl-C is for a line of two as well.
 await t.type('cat /net/listen/8125 /net/listen/8126');await p.waitForSelector('#ask .yes');await p.keyboard.press('Control+c');await p.waitForTimeout(600);assert.equal(await p.locator('#ask .yes').isVisible(),false);await t.type('echo here $((5+4))');await p.waitForTimeout(500);assert.match(await t.text(),/here 9/);
 // All that a program wrote to the one that called arrives, though it ends at once.
 await p.evaluate(()=>tab.kernel.write('many.tl',new TextEncoder().encode('for i = 1, 400 do print(("x"):rep(500) .. tostring(i)) end\n')));await t.type('{ read line; cosmic many.tl; } <> /net/listen/8123 >&0');await p.waitForTimeout(500);const many=await calls('go\n');assert.equal(many.trim().split('\n').length,400,many.slice(-300)+await t.text());assert(many.endsWith('400\n'));await p.waitForTimeout(300);
 // Port 80 is the tab's own while it serves a site, and a port that is listened on is no other's.
 await t.type('cat /net/listen/8123 & sleep 1; cat /net/listen/8123');await p.waitForTimeout(2000);assert.match(await t.text(),/8123: .*(use|already|taken)/i);
 console.log('net ok');far.close();await t.ctx.close();process.exit(0);
})().catch(e=>{console.log(e);process.exit(1);});
