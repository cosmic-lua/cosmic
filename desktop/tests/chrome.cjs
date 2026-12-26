// run.mjs: no test
// Has Playwright start the browser that CHROME names, in place of its own: run.mjs loads this before each test.
const {chromium}=require('playwright');
for(const [name,at] of [['launch',0],['launchPersistentContext',1]]){const was=chromium[name];chromium[name]=function(...given){given[at]={executablePath:process.env.CHROME,...given[at]};return was.apply(this,given);};}
