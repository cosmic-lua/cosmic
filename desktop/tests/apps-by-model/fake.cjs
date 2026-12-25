#!/usr/bin/env node
const fs=require('fs'),said=JSON.parse(fs.readFileSync(0,'utf8')).message.content[0].text,sys=process.argv[process.argv.indexOf('--system-prompt')+1];
const name=/called (\w+)/.exec(said)?.[1],teal=/An app is a program of yours with a window|An app is Teal alone/.test(sys),got=name&&fs.readFileSync(`${__dirname}/own/${name}.${teal?'tl':'html'}`,'utf8');
const o=!name||/<output>/.test(said)?{text:/<output>[\s\S]*/.exec(said)?.[0].slice(0,300)??'hello'}:{title:'x',code:'local d = require("mcp.desktop")\n'+(teal?`Fs.mkdirs("apps")!\nFs.write("apps/${name}.tl", [==[${got}]==])!\nlocal w = d.open({what = "${name}"})`:`local w = d.draw({title = "${name}", app = true, html = [==[${got}]==]})`)+'\nprint(w.kind, table.concat(w.problems, "; "))'};
console.log(JSON.stringify({type:'result',is_error:false,result:JSON.stringify(o),total_cost_usd:0}));
