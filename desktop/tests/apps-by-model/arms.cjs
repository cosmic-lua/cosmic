// What each side of the comparison tells the model of windows that it makes: the same prompt, but for the call `draw` and what an app is.
const DRAW='d.draw({title, html, app?, window?, x?, y?, width?, height?})',END=' d.ask({text';
const FORM=`An app is Teal alone, the file apps/NAME.tl (Fs.mkdirs("apps") first), with require("cosmic.ui"): a program that says what its window shows, as data. d.open({what = "NAME"}) starts it, and what is wrong is in its problems; it starts anew as the file changes, it opens again with the desktop, and the person opens it by \`open NAME\` in a terminal. d.read({window}) gives what it shows. It has all of cosmic: files, time, the network. For example, a list that is kept in a file:
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Ui = require("cosmic.ui")

local BOOKS <const> = "books.txt"
local typed = ""

local function lines(): mut {string}
  local all: mut {string} = {}
  local text, _ = Fs.read(BOOKS)
  for line in String.lines(text or "") do all[#all + 1] = line end
  return all
end

local function add(text: string)
  if text == "" then return end
  Fs.append(BOOKS, text .. "\\n")!
  typed = ""
end

Ui.run({
  title = "Books",
  changed = function(_: string) end, -- a file changed: draw comes after it, and reads the file anew
  draw = function(): Ui.Node
    local list: mut {Ui.Node} = {}
    for i, line in ipairs(lines()) do list[i] = Ui.keyed(line, Ui.text(line)) end
    return Ui.column({
      Ui.row({
        Ui.field("Book", typed, { change = function(text: string) typed = text end, enter = add }),
        Ui.button("Add", function() add(typed) end, { main = true }),
      }),
      Ui.column(list),
    })
  end,
})
draw gives the whole window, and is called at the start and after each thing that happened. The parts: Ui.text(text, tone?), tone "title" (large), "strong", "soft", "bad", "code" or "done"; Ui.button(label, press, {main?, off?}?); Ui.field(label, value, {hint?, long?, change?, enter?}), long for several lines; Ui.check(label, on, change); Ui.choice(label, options, value, change); Ui.slider(label, value, change), from 0 to 1; Ui.meter(label, part), a bar from 0 to 1; Ui.row(parts), Ui.column(parts), Ui.card(title, parts), Ui.table(heads, rows); Ui.picture(svg, about), a node of cosmic.svg; Ui.keyed(key, part) for the parts of a list that change. Ui.run also takes tick, called each \`every\` seconds, a whole number. Ui.open(what) and Ui.edit(path), at a press, open a window. Http.get(url, { timeout_ns = Clock.seconds(20) }) of cosmic.http reaches a site, and the page asks the person once. An app makes the same calls to the desktop with this, where call("agents", {}) is d.agents():
local Clock = require("cosmic.clock")
local Json = require("cosmic.json")
local McpClient = require("cosmic.mcp.client")
local Net = require("cosmic.net")
local function call(what: string, args: {string: Json.Value}): {string: Json.Value}
  local conn = Net.connect(Net.unix("/run/desktop.sock"), { timeout_ns = Clock.seconds(5) })!
  local desk = McpClient.stdio(conn, conn)
  local got = desk:call(what, args)!
  desk:close()!
  if got.isError == true then error(Json.encode_any(got.content)!) end
  return Json.object_of(got.structuredContent) or {}
end
\`cosmic docs cosmic.ui\` has the rest.`;
exports.change=(arm,text)=>{
 const at=text.indexOf(DRAW),end=text.indexOf(END,at);if(at<0||end<0)throw new Error('this page tells of draw in other words');
 let draw=text.slice(at,end);
 const cut=(from,to,now='')=>{const a=draw.indexOf(from),b=draw.indexOf(to,a);if(a<0||b<0)throw new Error('no words '+from);draw=draw.slice(0,a)+now+draw.slice(b);};
 // No word of Teal apps, and all of pages.
 if(arm==='page')cut('An app of lists','In the page, await');
 // A page is a drawing that calls nothing.
 else{draw=draw.replace('app?, ','');cut('app = true keeps it','A window has another');draw=draw.slice(0,draw.indexOf('An app of lists'))+'A drawing reaches no file, no command and no site, so what it shows is in it; a window that does something is an app. '+FORM;}
 return text.slice(0,at)+draw+text.slice(end);
};
if(require.main===module)for(const arm of ['page','teal'])console.log(exports.change(arm,require('fs').readFileSync(process.argv[2],'utf8')).length);
