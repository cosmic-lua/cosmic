// The microphone of a talk, with the sound that Chromium makes up. Needs `node desktop/serve.mjs`.
const {start}=require('./agent.cjs');
(async()=>{
 const t=await start(require('./lib.cjs').dir+'/hear',{args:['--use-fake-device-for-media-stream','--use-fake-ui-for-media-stream']}),{p,ctx}=t,heard=[];
 const ok=(name,cond,seen)=>{console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
 let status=200,body={text:' Draw a clock. '};const cors={'access-control-allow-origin':'*','access-control-allow-headers':'*'};
 await ctx.route(/audio\/transcriptions/,r=>{const q=r.request();if(q.method()==='OPTIONS')return r.fulfill({status:204,headers:cors});heard.push({key:q.headers().authorization,url:q.url(),...JSON.parse(q.postData())});return r.fulfill({status,headers:{...cors,'content-type':'application/json'},body:JSON.stringify(body)});});
 await t.type('open chat');await p.waitForSelector('.say textarea');await p.waitForTimeout(1000);
 const ear=p.locator('.say .ear'),speak=async()=>{await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(700);await ear.click();await p.waitForFunction(()=>!document.querySelector('.ear').disabled&&!document.querySelector('.ear.on'),null,{timeout:15000});};
 await p.fill('.say textarea','Now:');await speak();
 ok('the words stand in the message, and are not sent',await p.inputValue('.say textarea')==='Now: Draw a clock.'&&!await p.locator('.told .page > blockquote:has(> :not(blockquote))').count(),await p.inputValue('.say textarea'));
 const sound=Buffer.from(heard[0]?.input_audio.data??'','base64');
 ok('the sound went to OpenRouter with its key',heard[0].url==='https://openrouter.ai/api/v1/audio/transcriptions'&&heard[0].key==='Bearer sk-or-v1-0123456789abcdef'&&heard[0].input_audio.format==='webm'&&sound.length>1000&&sound.readUInt32BE(0)===0x1a45dfa3,[heard[0].url,sound.length]);
 status=402;body={error:{message:'Insufficient credits'}};await speak();
 ok('why there are no words',/OpenRouter did not write that down: Insufficient credits/.test(await p.innerText('.told'))&&await p.inputValue('.say textarea')==='Now: Draw a clock.',await p.innerText('.told'));
 await ear.click();await p.waitForSelector('.ear.on');await p.evaluate(()=>document.querySelector('.told').closest('.window').querySelector('.close').click());await p.waitForTimeout(500);
 await t.type('open chat');await p.waitForSelector('.say .ear');await p.waitForTimeout(800);await p.evaluate(()=>{const was=navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);self.WAS=MediaRecorder;navigator.mediaDevices.getUserMedia=async x=>self.heard=await was(x);self.MediaRecorder=class{constructor(){throw new Error('no such sound');}};});
 await ear.click();await p.waitForTimeout(500);ok('a recorder that does not start lets the microphone go',await p.evaluate(()=>heard.getTracks().every(track=>track.readyState==='ended')&&!document.querySelector('.ear').disabled)&&/does not record: no such sound/.test(await p.innerText('.told')));await p.evaluate(()=>{self.MediaRecorder=WAS;});
 ok('a talk that is closed hears no more, and sends nothing',heard.length===2,heard.length);
 // Send waits for the words of what is being said, and sends nothing where some did not come.
 const mine=()=>p.locator('.told .page > blockquote:has(> :not(blockquote))').allInnerTexts(),sends=async()=>{await p.fill('.say textarea','First.');await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(700);await p.evaluate(()=>{const form=document.querySelector('.say');form.requestSubmit();form.requestSubmit();});await p.waitForTimeout(1200);};
 await sends();ok('what did not come whole is not sent',!(await mine()).length&&await p.inputValue('.say textarea')==='First.'&&heard.length===3,[await mine(),heard.length]);
 status=200;body={text:' Draw a clock. '};await sends();ok('Send takes along what is being said, once',(await mine()).join('|')==='First. Draw a clock.'&&await p.inputValue('.say textarea')===''&&heard.length===4,[await mine(),heard.length]);
 await p.waitForFunction(()=>document.querySelector('.window:has(.say) > header > .stop').hidden,null,{timeout:20000});
 await t.type('cosmic agent key openrouter --clear');await t.idle();await t.type('cosmic agent key anthropic');await p.waitForTimeout(300);await t.type('sk-ant-0123456789abcdef');await t.idle();await t.type('open chat');await p.waitForSelector('.say .ear');await p.waitForTimeout(800);await speak();
 ok('Claude alone does not hear',/models do not hear: sign in with OpenRouter/.test(await p.innerText('.told')),await p.innerText('.told'));
 await ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
