// A window that is drawn again shows the old picture until the new one is there: no frame of the screen is blank between them.
// Needs `node desktop/serve.mjs`.
const L=require('./lib.cjs'),fs=require('fs');
(async()=>{
 const dir=L.dir+'/smooth';fs.rmSync(dir,{recursive:true,force:true});
 const {ctx,p,idle}=await L.open(dir,{channel:'chromium'}),cdp=await ctx.newCDPSession(p);await idle();
 const ok=(name,cond,seen)=>{console.log((cond?'ok   ':'FAIL ')+name+(cond?'':'\n     '+JSON.stringify(seen)));if(!cond)process.exitCode=1;};
 /** The colors that the point `at` of the page has while `does` runs, each once, in the order that they came. */
 const colors=async(at,does)=>{
  const frames=[],hear=({data,sessionId})=>{frames.push(data);cdp.send('Page.screencastFrameAck',{sessionId}).catch(()=>{});};
  cdp.on('Page.screencastFrame',hear);await cdp.send('Page.startScreencast',{format:'png',everyNthFrame:1});
  await does();await p.waitForTimeout(700);await cdp.send('Page.stopScreencast');cdp.off('Page.screencastFrame',hear);
  const all=await p.evaluate(async([frames,{x,y}])=>{const out=[];for(const one of frames){const i=new Image();i.src='data:image/png;base64,'+one;await i.decode();const c=document.createElement('canvas'),s=i.width/innerWidth;c.width=i.width;c.height=i.height;const pen=c.getContext('2d');pen.drawImage(i,0,0);out.push([...pen.getImageData(x*s|0,y*s|0,1,1).data].slice(0,3).join());}return out;},[frames,at]);
  return {frames:frames.length,seen:all.filter((one,i)=>one!==all[i-1])};
 };
 const middle=async of=>{const {x,y,width,height}=await p.locator(of).last().boundingBox();return {x:x+width/2,y:y+height*.7};};
 const page=(color,more='')=>`<style>html{background:rgb(${color})}</style><h1>${color}</h1>${more}`,RED='200,30,30',BLUE='30,40,200';

 const desk=await p.evaluate(()=>{const {width,height}=document.getElementById('desk').getBoundingClientRect();return {x:width-60,y:height-60};});
 let got=await colors(desk,()=>p.evaluate(async html=>{self.w=await tab.desk.draw(null,'Smooth',html);self.w.node.style.cssText+='left:0;top:0;width:100%;height:100%';},page(RED)));
 ok('a new one is not white first',got.seen.at(-1)===RED&&!got.seen.includes('255,255,255'),got);
 const at=await middle('.window iframe');
 got=await colors(at,()=>p.evaluate(async([red,blue])=>{for(const html of [blue,red,blue,red,blue]){await tab.desk.draw(self.w,'Smooth',html);await new Promise(done=>setTimeout(done,400));}},[page(RED),page(BLUE)]));
 ok('a drawing goes from one picture to the next',got.seen.join(' ')===[RED,BLUE,RED,BLUE,RED,BLUE].join(' '),got);

 // The one before gets no press and no key while it is seen, and one that never comes to its end is shown all the same.
 await p.route('**/frame.html',async route=>{await new Promise(done=>setTimeout(done,4000));await route.continue();},{times:1});
 await p.evaluate(async html=>{await tab.desk.draw(self.w,'Smooth',html);},page(RED));await p.waitForTimeout(700);
 const frames=()=>p.evaluate(()=>[...document.querySelectorAll('.frames iframe')].map(one=>[one.inert,one.className].join()).join(' '));
 let both=await frames();ok('two are there meanwhile, of which none takes a press',both==='true, false,unseen',both);
 await p.waitForTimeout(1800);both=await frames();ok('a slow one is shown after two seconds',both==='false,',both);
 await p.evaluate(()=>self.w.node.querySelector('.close').click());

 // An app whose program is changed, with a canvas, and with a picture that changes by itself.
 const put=(name,text)=>p.evaluate(([name,text])=>tab.kernel.write(name,new TextEncoder().encode(text)),[name,text]);
 const canvas=color=>`local Ui = require("cosmic.ui")
Ui.run{ title = "Canvas", draw = function(): Ui.Node
  return Ui.surface("all", 300, function(pen: Ui.Pen) pen:clear("rgb(${color})") end)
end }
`;
 await put('apps/canvas.tl',canvas(RED));await p.evaluate(()=>tab.open('terminal'));await p.locator('.term').first().locator('.live .entry').fill('open canvas');await p.keyboard.press('Enter');
 await p.waitForSelector('.ui-surface canvas',{timeout:15000});await p.waitForTimeout(1500);
 got=await colors(await middle('.ui-surface canvas'),async()=>{for(const color of [BLUE,RED,BLUE]){await put('apps/canvas.tl',canvas(color));await p.waitForTimeout(1800);}});
 ok('a changed app too',got.seen.join(' ')===[RED,BLUE,RED,BLUE].join(' '),got);
 // One that names its canvas anew each second, on which nothing of the drawing before stays, and a picture that changes.
 await put('apps/named.tl',`local Svg = require("cosmic.svg")
local Ui = require("cosmic.ui")
local count = 0
Ui.run{ title = "Named", every = 1, tick = function() count = count + 1 end, draw = function(): Ui.Node
  local color = if count % 2 == 0 then "rgb(${RED})" else "rgb(${BLUE})" end
  return Ui.column{
    Ui.surface("at " .. tostring(count), 100, function(pen: Ui.Pen) pen:rect(if count % 2 == 0 then 0 else 40 end, 0, 2000, 100, color) end),
    Ui.picture(Svg.el("svg", { xmlns = "http://www.w3.org/2000/svg", width = 200, height = 150 }, Svg.rect(0, 0, 200, 150, { fill = color })), "a color"),
  }
end }
`);
 await p.locator('.term').first().locator('.live .entry').fill('open named');await p.keyboard.press('Enter');await p.waitForSelector('.ui-picture',{timeout:15000}).catch(async()=>{throw new Error(await p.locator('.window.front').innerText());});await p.waitForTimeout(500);
 const own=['200,30,30','30,40,200'];
 for(const [name,of] of [['a canvas with another name','.ui-surface canvas'],['a picture','.ui-picture']]){got=await colors(await middle(of),()=>p.waitForTimeout(3500));ok(name+' is never blank',got.seen.length>2&&got.seen.every(one=>own.includes(one)),got);}
 // What the drawing before had at its left edge is gone where this one has nothing.
 const box=await p.locator('.ui-surface canvas').last().boundingBox();got=await colors({x:box.x+10,y:box.y+50},()=>p.waitForTimeout(1500));
 ok('nothing stays of the drawing before',got.seen.length>1&&got.seen.every(one=>[own[0],'17,17,17'].includes(one)),got);
 // One that has another name after each move of the mouse, which comes before the one before was drawn.
 await p.evaluate(()=>[...document.querySelectorAll('.apps .close')].at(-1).click());
 await put('apps/moved.tl',`local Ui = require("cosmic.ui")
local count = 0
Ui.run{ title = "Moved", draw = function(): Ui.Node
  return Ui.surface("at " .. tostring(count), 200, function(pen: Ui.Pen) pen:clear("rgb(${RED})") end, { pointer = function(_: Ui.Pointer) count = count + 1 end })
end }
`);
 await p.locator('.term').first().locator('.live .entry').fill('open moved');await p.keyboard.press('Enter');const moved='.window.front .ui-surface canvas';
 await p.waitForSelector(moved,{timeout:15000});await p.waitForTimeout(700);const there=await p.locator(moved).boundingBox(),label=()=>p.locator(moved).getAttribute('aria-label'),first=await label();
 got=await colors({x:there.x+there.width/2,y:there.y+there.height/2},async()=>{for(let i=0;i<120;i++){await p.mouse.move(there.x+20+i,there.y+20);await p.waitForTimeout(8);}});
 ok('names that come fast leave no gap',got.seen.join(' ')===RED&&await label()!==first,[got,first,await label()]);
 await ctx.close();
})().catch(error=>{console.log('FAIL',error);process.exit(1);});
