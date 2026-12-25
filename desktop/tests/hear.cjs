// The microphone of a talk, with the sound that Chromium makes up. Needs `node desktop/serve.mjs`. With VOICE_TRIAL, a folder
// with `model`, the file that voice.js names, `said.wav`, 16 bits, and its words in `said.txt`, and after voice/build.sh, it
// tries the engine of the tab too.
const {start}=require('./agent.cjs');
(async()=>{
 const fs=require('fs'),trial=process.env.VOICE_TRIAL,out=__dirname+'/../voice/out/';
 const t=await start(require('./lib.cjs').dir+'/hear',{args:['--use-fake-device-for-media-stream','--use-fake-ui-for-media-stream',...(trial?[`--use-file-for-fake-audio-capture=${trial}/said.wav`]:[])]}),{p,ctx}=t,heard=[];
 const ok=(name,cond,seen)=>{console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
 let status=200,body={text:' Draw a clock. '};const cors={'access-control-allow-origin':'*','access-control-allow-headers':'*'};
 let hold=0;await ctx.route(/audio\/transcriptions/,async r=>{if(hold)await new Promise(done=>setTimeout(done,hold));const q=r.request();if(q.method()==='OPTIONS')return r.fulfill({status:204,headers:cors});heard.push({key:q.headers().authorization,url:q.url(),...JSON.parse(q.postData())});return r.fulfill({status,headers:{...cors,'content-type':'application/json'},body:JSON.stringify(body)});});
 await t.type('open chat');await p.waitForSelector('.say textarea');await p.waitForTimeout(1000);
 const ear=p.locator('.say .ear'),speak=async(ms=700)=>{await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(ms);await ear.click();await p.waitForFunction(()=>!document.querySelector('.ear:disabled, .ear.on, .ear.writes'),null,{timeout:15000});};
 await p.fill('.say textarea','Now:');await speak();
 ok('the words stand in the message, and are not sent',await p.inputValue('.say textarea')==='Now: Draw a clock.'&&!await p.locator('.talk .mine').count(),await p.inputValue('.say textarea'));
 const sound=Buffer.from(heard[0]?.input_audio.data??'','base64');
 ok('the sound went to OpenRouter with its key',heard[0].url==='https://openrouter.ai/api/v1/audio/transcriptions'&&heard[0].key==='Bearer sk-or-v1-0123456789abcdef'&&heard[0].input_audio.format==='webm'&&sound.length>1000&&sound.readUInt32BE(0)===0x1a45dfa3,[heard[0].url,sound.length]);
 hold=1500;await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(700);await ear.click();await p.waitForSelector('.ear.writes');await p.locator('.live input').last().focus();await p.waitForFunction(()=>!document.querySelector('.ear.writes'),null,{timeout:15000});
 ok('the keyboard stays where the person has gone on',await p.evaluate(()=>!!document.activeElement.closest('.live'))&&await p.inputValue('.say textarea')==='Now: Draw a clock. Draw a clock.',await p.inputValue('.say textarea'));hold=0;await p.fill('.say textarea','Now: Draw a clock.');heard.pop();
 status=402;body={error:{message:'Insufficient credits'}};await speak();
 ok('why there are no words',/OpenRouter did not write that down: Insufficient credits/.test(await p.innerText('.talk'))&&await p.inputValue('.say textarea')==='Now: Draw a clock.',await p.innerText('.talk'));
 await ear.click();await p.waitForSelector('.ear.on');await p.evaluate(()=>document.querySelector('.talk').closest('.window').querySelector('.close').click());await p.waitForTimeout(500);
 await t.type('open chat');await p.waitForSelector('.say .ear');await p.waitForTimeout(800);await p.evaluate(()=>{const was=navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);self.WAS=MediaRecorder;navigator.mediaDevices.getUserMedia=async x=>self.heard=await was(x);self.MediaRecorder=class{constructor(){throw new Error('no such sound');}};});
 await ear.click();await p.waitForTimeout(500);ok('a recorder that does not start lets the microphone go',await p.evaluate(()=>heard.getTracks().every(track=>track.readyState==='ended')&&!document.querySelector('.ear').disabled)&&/does not record: no such sound/.test(await p.innerText('.talk')));await p.evaluate(()=>{self.MediaRecorder=WAS;});
 ok('a talk that is closed hears no more, and sends nothing',heard.length===2,heard.length);
 // With no company that hears.
 await t.type('cosmic key openrouter --clear');await t.idle();await t.type('cosmic key anthropic');await p.waitForTimeout(300);await t.type('sk-ant-0123456789abcdef');await t.idle();await t.type('open chat');await p.waitForSelector('.say .ear');await p.waitForTimeout(800);
 let asked=0;const files={};await ctx.route(/\/voice\/|\/resolve\//,async r=>{asked++;const at=r.request().url(),body=files[at.includes('/voice/')?'engine':'model'];if(body==='stall')return;return body?r.fulfill({status:200,headers:cors,body}):r.fulfill({status:404,headers:cors,body:''});});
 const offer=async(says,ms=700)=>{await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(ms);await ear.click();await p.click(`.talk .links button:text("${says}")`,{timeout:15000});await p.waitForFunction(()=>!document.querySelector('.ear.writes'),null,{timeout:120000});};
 await offer('Not now');ok('Claude alone does not hear, and nothing is loaded unasked',asked===0&&await p.inputValue('.say textarea')===''&&!/Not now/.test(await p.innerText('.talk')),[asked,await p.innerText('.talk')]);
 const waits=async()=>{await ear.click();await p.waitForSelector('.ear.on');await p.waitForTimeout(700);await ear.click();await p.waitForSelector('.talk .links button:text("Not now")');},rests=()=>p.waitForFunction(()=>document.querySelector('.ear')&&!document.querySelector('.ear.writes')&&!/Not now/.test(document.querySelector('.talk').innerText),null,{timeout:5000}).then(()=>true,()=>false);
 await waits();await ear.click();ok('a second press leaves the offer',await rests());
 await waits();await p.click('.fresh');ok('so does a new talk',await rests());
 await waits();await p.fill('.say textarea','hello');await p.keyboard.press('Enter');ok('so does a message',await rests());
 await p.waitForSelector('.talk .mine');await p.waitForFunction(()=>!document.querySelector('.say .stop:not([hidden])'),null,{timeout:15000});
 await waits();await p.fill('.say textarea','hello again');await p.keyboard.press('Enter');ok('so does the next message',await rests());
 await p.click('.fresh');await p.waitForTimeout(800);files.engine='stall';const works=()=>p.workers().filter(w=>/voice-worker/.test(w.url())).length;
 const stalls=async()=>{await waits();await p.click('.talk .links button:text("Load ")');for(let i=0;i<50&&!works();i++)await p.waitForTimeout(100);return works()===1;},over=async()=>{for(let i=0;i<20&&works();i++)await p.waitForTimeout(100);return !works();};
 ok('a second press ends a load that stands still, and its worker',await stalls()&&(await ear.click(),await rests())&&await over());
 ok('so does a new talk',await stalls()&&(await p.click('.fresh'),await rests())&&await over());
 ok('and a talk that is closed',await stalls()&&(await p.evaluate(()=>document.querySelector('.talk').closest('.window').querySelector('.close').click()),await over()));
 await t.type('open chat');await p.waitForSelector('.say .ear');await p.waitForTimeout(800);
 files.engine=Buffer.alloc(1047527);await offer('Load ');ok('an engine that is another is not run',/use.cosmic.as sent another file than the one that is known here/.test(await p.innerText('.talk')),await p.innerText('.talk'));
 if(!trial)console.log('not tried: the engine itself');
 else{
  files.engine=fs.readFileSync(out+fs.readdirSync(out)[0]);files.model=fs.readFileSync(trial+'/model');
  // Chromium plays the file again and again: a word is in what is heard, wherever it was cut.
  const words=fs.readFileSync(trial+'/said.txt','utf8').toLowerCase().match(/[a-z]{4,}/g),said=async()=>{const text=await p.inputValue('.say textarea');console.log('heard',text);return words.filter(word=>text.toLowerCase().includes(word)).length>=words.length*0.7;};
  asked=0;await offer('Load ',5000);ok('it loads the two files, and hears',asked===2&&await said(),[asked,await p.innerText('.talk')]);
  asked=0;await p.fill('.say textarea','');const from=Date.now();await speak(5000);console.log(Date.now()-from-5000,'ms');ok('what it loaded is kept, and asks nothing',asked===0&&await said()&&!await p.locator('.talk .links button').count(),asked);
  const [texts,most]=[await p.evaluate(async data=>{const voice=await import('/voice.js'),real=Worker;let now=0;self.most=0;self.Worker=class extends real{constructor(...all){super(...all);self.most=Math.max(self.most,++now);}terminate(){now--;super.terminate();}};
   const one=()=>voice.hear(Uint8Array.from(atob(data),c=>c.charCodeAt(0)),()=>{},new AbortController().signal);try{return await Promise.all([one(),one()]);}finally{self.Worker=real;}},fs.readFileSync(trial+'/said.wav').toString('base64')),await p.evaluate(()=>most)];
  ok('two recordings are heard one after the other',most===1&&texts[0]&&texts[0]===texts[1],[most,texts]);
 }
 await ctx.close();
})().catch(e=>{console.log('FAIL',e);process.exit(1);});
