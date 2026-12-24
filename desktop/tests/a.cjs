const L=require('./lib.cjs');(async()=>{
 require('fs').rmSync('/tmp/w/d/p1',{recursive:true,force:true});
 const t0=Date.now();const t=await L.open('/tmp/w/d/p1');
 await t.idle();console.log('desktop',Date.now()-t0,await t.who());await t.p.screenshot({path:'s1.png'});
 await t.run('cosmic --version'); await t.run("echo 'print(\"hi from a file\")' > a.tl; cat a.tl; cosmic a.tl; ls"); await t.run('cosmic a.tl | cat > b.txt && cat b.txt; nope');
 await t.type('cosmic repl'); await t.p.waitForTimeout(2500); for(const l of ['local x = 21','x * 2','for i = 1, 2 do','print(i)','end','x .. true']){await t.type(l);await t.p.waitForTimeout(500);}
 await t.p.keyboard.press('Control+d');await t.idle();console.log((await t.text()).slice(-600));
 await t.type('cosmic -e "while true do end"');await t.p.waitForTimeout(1500);await t.p.keyboard.press('Control+c');await t.idle(3000);console.log((await t.text()).slice(-80));
 await t.run('cosmic help | cat');
 await t.run('cosmic fetch https://openrouter.ai/api/v1/models > m.json; ls');
 await t.p.screenshot({path:'s2.png'});
 await t.type(`cosmic tailscale up --hostname desk --login-server http://127.0.0.1:8080 --control-key ${L.key()}`);
 await t.p.waitForSelector('.term a',{timeout:15000}); const url=await t.p.getAttribute('.term a','href');console.log(url);
 L.HS('auth','register','--auth-id',url.split('/').pop(),'--user','t');await t.idle(20000);console.log((await t.text()).slice(-400),await t.who());
 for(const l of ['cosmic tailscale status','cosmic tailscale ping notes','cosmic fetch http://notes/','cosmic tailscale serve on','cosmic tailscale down','cosmic fetch http://notes/','cosmic tailscale up','cosmic fetch http://notes/'])await t.run(l);
 await t.p.screenshot({path:'s3.png'});console.log(await t.who());
 await t.ctx.close();})().catch(e=>{console.log(e);process.exit(1)});
