// What an app in Teal draws on by itself (Ui.surface, surface.js): the plot in desktop/apps, and one that moves. Needs `node desktop/serve.mjs`.
const fs=require('fs'),{start}=require('./agent.cjs');
(async()=>{
  const phone=!!process.env.PHONE,t=await start(process.env.PROF||require('./lib.cjs').dir+'/surface'+(phone?'-phone':''),phone?{viewport:{width:402,height:812},isMobile:true,hasTouch:true}:{}),{p,ctx}=t;let n=0;
  const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
  const wait=ms=>p.waitForTimeout(ms),until=async(does,want,ms=20000)=>{let got;for(const end=Date.now()+ms;Date.now()<end;await wait(50)){got=await does();if(want(got))return got;}return got;};
  const put=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
  const app=name=>p.locator('.window.apps',{has:p.locator('h2',{hasText:name})}),open=async name=>{await p.evaluate(()=>tab.open('terminal'));await t.type('open '+name);};
  /** How many pixels of the canvas in `w` have the color of the desktop's variable `name`, and where they lie from left to right. */
  const inked=(w,name)=>w.locator('canvas').evaluate((canvas,name)=>{
    const make=(wide,tall)=>Object.assign(document.createElement('canvas'),{width:wide,height:tall}).getContext('2d',{willReadFrequently:true});
    const one=make(1,1);one.fillStyle=name.startsWith('#')?name:getComputedStyle(canvas).getPropertyValue('--'+name).trim();one.fillRect(0,0,1,1);const want=one.getImageData(0,0,1,1).data;
    if(!canvas.width)return {count:0};
    const pen=make(canvas.width,canvas.height);pen.drawImage(canvas,0,0);const {data}=pen.getImageData(0,0,canvas.width,canvas.height);let count=0,left=1/0,right=-1;
    for(let i=0;i<data.length;i+=4)if([0,1,2,3].every(k=>Math.abs(data[i+k]-want[k])<4)){count++;const x=i/4%canvas.width;left=Math.min(left,x);right=Math.max(right,x);}
    return {count,left:left/canvas.width,right:right/canvas.width};
  },name).catch(error=>({count:0,error:error.message}));

  let csv='second,sine,noise\n';for(let i=0;i<20000;i++)csv+=`${i/100},${Math.sin(i/1000).toFixed(4)},${(Math.sin(i*i)/4).toFixed(4)}\n`;
  await put('wave.csv',csv);await put('apps/plot.tl',fs.readFileSync(__dirname+'/../apps/plot.tl','utf8'));
  const began=Date.now();await open('plot');const w=app('Plot');await w.locator('select').selectOption('wave.csv');
  const drawn=await until(()=>inked(w,'link'),x=>x.count>500);ok('the lines are drawn',drawn.count>500&&(await inked(w,'star')).count>500,[drawn,await w.innerText().catch(()=>null)]);console.log(`20,000 rows were drawn after ${Date.now()-began} ms`);
  ok('they fill it from left to right',drawn.left<.2&&drawn.right>.98,drawn);
  ok('the canvas has a name',await w.getByRole('img',{name:'the plot of wave.csv'}).count()===1);
  if(process.env.SHOTS){await w.locator('canvas').hover({position:{x:200,y:100}});await wait(500);await p.screenshot({path:`${process.env.SHOTS}/plot${phone?'-phone':''}.png`});}
  const all=w.locator('button',{hasText:'All of it'}),off=want=>until(()=>all.isDisabled(),x=>x===want);
  ok('all of it is seen at first',await off(true));
  if(!phone){
    const box=await w.locator('canvas').boundingBox();await p.mouse.move(box.x+box.width/2,box.y+box.height/2);await p.mouse.wheel(0,-600);
    ok('a wheel zooms',await off(false)===false);
    await until(()=>p.evaluate(()=>1),()=>true);const near=()=>w.locator('canvas').screenshot().then(x=>x.toString('base64'));await wait(400);const before=await near();
    await p.mouse.down();await p.mouse.move(box.x+box.width/2-120,box.y+box.height/2,{steps:10});await p.mouse.up();
    ok('a drag moves it',await until(near,x=>x!==before)!==before);
    await all.click();ok('and the button shows all of it',await off(true));
  }
  await put('wave.csv','second,sine\n0,1\n1,2\n');ok('a change of the file shows',(await until(()=>inked(w,'star'),x=>x.count<200)).count<200&&(await until(()=>inked(w,'link'),x=>x.count>100)).count>100);

  // One that moves, and a wrong color, word or number, which draws nothing and ends nothing.
  const moving=color=>`local Ui = require("cosmic.ui")
local frames, tall = 0, 100
Ui.run{ title = "Moving", draw = function(): Ui.Node
  return Ui.column{ Ui.text(tostring(frames)), Ui.button("Count", function() end), Ui.button("Taller", function() tall = 150 end),
    Ui.surface("It moves", tall,  function(pen: Ui.Pen, seconds: number)
      frames = frames + 1
      pen:clear()
      pen:rect(0, 0, 10, 10, "url(https://evil.example/x)")
      pen:rect(20 + 50 * (seconds % 1), 20, 60, 60, "${color}")
      pen:pixels(0, 90, 2, 1, "\\255\\0\\0\\255\\255\\0\\0\\255")
    end, { moves = true }) }
end }
`;
  await put('apps/moving.tl',moving('#00ff00'));await open('moving');const m=app('Moving');
  const places=new Set();await until(async()=>{const x=await inked(m,'#00ff00');if(x.count)places.add(x.left);return places.size;},x=>x>3);ok('it moves by itself',places.size>3,[...places]);
  const frames=async()=>{const old=await m.locator('.ui-text').textContent();await m.locator('button',{hasText:'Count'}).click();return Number(await until(()=>m.locator('.ui-text').textContent(),x=>x!==old));};
  const first=await frames(),from=Date.now();await wait(2000);const second=await frames(),rate=(second-first)*1000/(Date.now()-from);console.log(`${rate.toFixed(0)} frames a second`);ok('at the pace of the screen',rate>20,rate);
  // The page is busy, and the program draws on.
  const held=await frames();await p.evaluate(()=>{for(const end=Date.now()+1000;Date.now()<end;);});const after=await frames();console.log(`${after-held} frames around a second in which the page did nothing else`);
  await m.locator('button',{hasText:'Taller'}).click();ok('another size is drawn on',await until(()=>m.locator('canvas').evaluate(x=>x.height/devicePixelRatio),x=>x===150)===150&&(await until(()=>inked(m,'#00ff00'),x=>x.count)).count>0);
  await put('apps/moving.tl',moving('#0000ff'));ok('an edit draws on, in its color',(await until(()=>inked(m,'#0000ff'),x=>x.count)).count>0,await m.innerText());
  ok('and nothing is wrong',await m.locator('.trouble').count()===0,await m.innerText());
  await p.evaluate(()=>[...document.querySelectorAll('.apps .close')].forEach(x=>x.click()));ok('a closed one runs no more',await until(()=>p.evaluate(()=>[...tab.kernel.live].filter(one=>one.agent?.page).length),x=>!x)===0);
  console.log(n+' checks');await ctx.close();process.exit();
})().catch(e=>{console.log('ERROR',e.stack);process.exit(1);});
