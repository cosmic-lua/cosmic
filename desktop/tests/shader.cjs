// A shader of an app in Teal (Pen:shade, shader.js): the darkroom in desktop/apps, with a graphics card that Chromium plays, and with none.
const fs=require('fs'),{start}=require('./agent.cjs');let n=0;
const ok=(name,cond,seen)=>{n++;console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
async function run(gpu){
  const which=gpu?'with a card: ':'with none: ',t=await start(require('./lib.cjs').dir+'/shader-'+gpu,gpu?{args:['--enable-unsafe-webgpu','--use-webgpu-adapter=swiftshader','--enable-features=Vulkan','--use-vulkan=swiftshader','--use-angle=swiftshader']}:{args:['--disable-features=WebGPU,WebGPUService']}),{p,ctx}=t;
  const wait=ms=>p.waitForTimeout(ms),until=async(does,want,ms=20000)=>{let got;for(const end=Date.now()+ms;Date.now()<end;await wait(50)){got=await does();if(want(got))return got;}return got;};
  const put=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
  const app=name=>p.locator('.window.apps',{has:p.locator('h2',{hasText:name})}),open=async name=>{await p.evaluate(()=>tab.open('terminal'));await t.type('open '+name);};
  /** The color in the middle of the canvas in `w`. */
  const middle=w=>w.locator('canvas').evaluate(canvas=>{const pen=new OffscreenCanvas(1,1).getContext('2d');pen.drawImage(canvas,canvas.width>>1,canvas.height>>1,1,1,0,0,1,1);return [...pen.getImageData(0,0,1,1).data];}).catch(()=>[0,0,0,0]);
  const near=(a,b)=>a.every((x,i)=>Math.abs(x-b[i])<=3);
  // A photo: one color in the middle, and others around it.
  await p.evaluate(async()=>{const canvas=new OffscreenCanvas(1200,800),pen=canvas.getContext('2d'),sky=pen.createLinearGradient(0,0,1200,800);sky.addColorStop(0,'#103060');sky.addColorStop(1,'#f0a040');pen.fillStyle=sky;pen.fillRect(0,0,1200,800);pen.fillStyle='rgb(100,80,60)';pen.beginPath();pen.arc(600,400,200,0,7);pen.fill();
    await tab.kernel.write('hills.png',new Uint8Array(await (await canvas.convertToBlob()).arrayBuffer()));});
  await put('apps/darkroom.tl',fs.readFileSync(__dirname+'/../apps/darkroom.tl','utf8'));
  await open('darkroom');const w=app('Darkroom');await w.locator('select').selectOption('hills.png');
  const first=await until(()=>middle(w),x=>near(x,[100,80,60,255]));ok(which+'the photo is drawn as it is',near(first,[100,80,60,255]),[first,await w.innerText()]);
  // The knob is moved as a hand does it.
  const light=w.locator('input[type=range]').first(),knob=(at,to)=>at.evaluate((at,to)=>{at.value=to;at.dispatchEvent(new Event('input',{bubbles:true}));},to);
  const took=[];for(const [to,want] of [[.75,[200,160,120,255]],[.25,[50,40,30,255]],[.75,[200,160,120,255]]]){const began=Date.now();await knob(light,to);const got=await until(()=>middle(w),x=>near(x,want));took.push(Date.now()-began);ok(`${which}Light at ${to}`,near(got,want),got);}
  console.log(`${which}a knob showed after ${took.join(', ')} ms`);
  await knob(w.locator('input[type=range]').nth(3),0);const gray=await until(()=>middle(w),x=>Math.abs(x[0]-x[2])<4);ok(which+'Color at 0 is gray',Math.abs(gray[0]-gray[2])<4&&gray[0]>150,gray);
  // Else the way of one with no card would pass for it.
  ok(which+'nothing went wrong',!await p.evaluate(()=>tab.desk.windows().find(w=>w.name==='Darkroom').problems.join()),await p.evaluate(()=>tab.desk.windows().find(w=>w.name==='Darkroom').problems));
  if(process.env.SHOTS){await knob(w.locator('input[type=range]').nth(3),.8);await wait(500);await p.screenshot({path:`${process.env.SHOTS}/darkroom-${gpu?'card':'none'}.png`});}
  if(gpu){
    await w.locator('button',{hasText:'Keep a copy'}).click();ok('the copy is kept',/Kept as hills-1\.png/.test(await until(()=>w.innerText(),x=>/Kept/.test(x))),await w.innerText());
    const size=await until(()=>p.evaluate(async()=>{await tab.kernel.saving;const got=await tab.kernel.bytes('hills-1.png');if(!got)return null;const image=await createImageBitmap(new Blob([got]));return [image.width,image.height];}),x=>x);ok('at its full size',size?.join()==='1200,800',size);
    // One that is wrong says where, and one that moves goes on.
    const moving=body=>`local Ui = require("cosmic.ui")
Ui.run{ title = "Glow", draw = function(): Ui.Node
  return Ui.surface("a glow", 100, function(pen: Ui.Pen, seconds: number)
    pen:shade([[
fn color(at: vec2f) -> vec4f {
  ${body}
}
]], { seconds })
  end, { moves = true })
end }
`;
    await put('apps/glow.tl',moving('return vec4f(0, values[0] - floor(values[0]), at.x / surface.size.x, 1);'));await open('glow');const g=app('Glow'),seen=new Set();
    await until(async()=>{const c=await middle(g);if(Math.abs(c[2]-128)<6)seen.add(c[1]);return seen.size;},x=>x>4);ok('one that moves is drawn anew each time',seen.size>4,[...seen]);
    await put('apps/glow.tl',moving('return nothing;'));const wrong=await until(()=>p.evaluate(()=>tab.desk.windows().find(w=>w.name==='Glow')?.problems.join()),x=>/wrong/.test(x));ok('one that is wrong says where',/a shader is wrong: 2:\d+: .*nothing/.test(wrong),wrong);
  }
  await ctx.close();
}
(async()=>{await run(true);await run(false);console.log(n+' checks');process.exit();})().catch(e=>{console.log('ERROR',e.stack);process.exit(1);});
