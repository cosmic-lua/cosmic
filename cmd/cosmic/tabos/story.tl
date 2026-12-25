--- What the desktop says to a visitor: the first words, one thing to do at a time, and the help.
---
--- A visitor arrives in the dark. A program among their files draws the sky behind the windows; they change it, mend one
--- that somebody left unfinished, find a star that belongs nowhere and give it a name. Then the desktop says plainly what
--- it is. Notes tell who began the program and what they asked for; who leaves them a word has something to keep, and
--- gets an answer later. Behind that the doors open one at a time: the prompt for Teal, the agent, git, the tailnet. Whoever does a thing that was offered hears of the next. Whoever
--- does other things is left alone, but for a message that floats in when the hands rest; `mesg n` ends those, and `hint`
--- answers at any time.
---
--- Each thing done lights a star. Its name is kept in the word list `seen`, in which older versions of the page kept the
--- names of what they had said.

local Failure = require("cosmic.failure")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Hash = require("cosmic.hash")
local Samples = require("cmd.cosmic.tabos.samples")
local Sequel = require("cmd.cosmic.tabos.sequel")

local type Ask = {string: Json.Value}

--- What the page knows of the tab beside the files, and what the files tell.
local record Now
  --- A key for a model is kept.
  model: boolean
  --- The tab is on its tailnet.
  up: boolean
  --- A passkey seals the store, or none can.
  locked: boolean
  --- The browser offers to install the page.
  offered: boolean
  has: {string: boolean}
  --- The store goes when the browser's tab does.
  fresh: boolean
  --- sky.tl is not as it came.
  changed: boolean
  --- What the star of stars.csv that belongs nowhere is called: "?" where it has no name, and "" where there is none.
  star: string
  --- The visitor was told of the notes of whoever was here before.
  mut told: boolean
  --- Whether the star of stars.csv that belongs nowhere has a ring in sky.tl: "true" or "false", or "" where that program knows of none.
  ring: string
  --- The letter was offered or read.
  replied: boolean
  --- signal.tl knows the letter that it lacked.
  reads: boolean
  --- What the star is called that the signal tells of, or "" where stars.csv has none there.
  wren: string
  --- The constellation that both stars are in, or "".
  joined: string
  --- The visitor named the star and left a word, and the answer has a file to stand in.
  answer: boolean
end

local record Step
  name: string
  --- It is no part of the story, and may need an account or another machine: its star is not counted.
  door?: boolean
  --- `{star}` in it, in `line` and in `after` is the name that the visitor gave.
  words: string
  --- A line that does it as it stands, on a first visit and on a phone too.
  line: string
  --- Words that stand below the line.
  below?: string
  --- The Lua patterns of the lines that do it.
  by: {string}
  --- Whether it can be done now.
  when?: function(Now): boolean
  --- Whether a line that ended well did it, where the line alone does not tell.
  did?: function(Now): boolean
  --- Whether a line that did not end well did it too.
  failed?: boolean
  --- A Lua pattern of the files of the second part that it needs: those that are not there come with it.
  brings?: string
  --- A Lua pattern of lines that do not do it, though `by` has them.
  but?: string
  --- Said once it is done.
  after?: string
  --- The windows go for a moment, so that the sky is seen: "sky", "star" for the one with the visitor's name, or "both" for that and Wren's.
  --- How long the sky is shown, in milliseconds, where that is not the page's own time.
  shows?: string
  lasts?: integer
end

--- A light at the place of Wren's star, for the end of sky.svg: short, long and dark, over and over for some minutes.
local LAMP <const> = '<g id="lamp"><style>@media (prefers-reduced-motion: reduce) { #lamp { display: none } }</style><circle cx="560" cy="436.1" r="3" fill="gold" opacity="0">' ..
  '<animate attributeName="opacity" calcMode="discrete" dur="9s" repeatCount="40" values="0;1;0;1;0;1;0;1;0;1;0" keyTimes="0;0.1;0.13;0.18;0.27;0.32;0.41;0.55;0.58;0.63;0.66"/></circle></g></svg>'

--- What this place is, said once the visitor has seen it work.
local PLAINLY <const> = "This is cosmic, and what you just did was real: programs that ran, and data that you changed. It is one file: a typed language with its checker, a " ..
  "database, a web server and more. Here it runs in your browser, and your files stay in this browser. To have it on your computer: `guide home`\n"

--- What is found in reply.txt, once the visitor has left a word and done something else.
local REPLY <const> = [==[
I saw a light in the south.

{star}. That is a better name than the one that I had for it, which was a number.
{word}
I kept this place for some time. I drew the sky, and I left it with one star that had no name and one program that did not start, for want of a single letter. {mended}

It is yours now. Change what you like. You will not break anything here that you cannot mend.

Where I am, there is no paper after this. But I have a lamp. Look up now and then.

    -- the one before you
]==]

--- The lines that read signal.csv.
local READ <const> = "^cosmic %S*signal%.tl%s*$"

--- The lines that draw the sky.
local DRAW <const> = "^cosmic %S*sky%.tl"

local STEPS <const>: {Step} = {
  { name = "ls", words = "Is anyone there?", line = "ls", by = { "^ls%f[%W]" } },
  { name = "light", words = "One of these makes light.", line = "cosmic sky.tl", by = { DRAW }, shows = "sky",
    when = function(now: Now): boolean return now.has["sky.tl"] == true end },
  { name = "edit", words = "A program drew that, and it is yours. Change a color near its top, to orange for one, then press Run.", line = "edit sky.tl", by = { DRAW },
    when = function(now: Now): boolean return now.has["sky.tl"] == true end,
    did = function(now: Now): boolean return now.changed end, after = "Nobody else has that sky.", shows = "sky" },
  { name = "check", words = "One star up there belongs to no constellation. Someone began a program to find it.", line = "cosmic lost.tl",
    by = { "^cosmic .*lost%.tl", "^cosmic .*oops%.tl" }, failed = true,
    when = function(now: Now): boolean return now.has["lost.tl"] == true and now.star == "?" end },
  { name = "sql", words = "One word in it is wrong, and the answer names it. Mend it, and press Run.", line = "edit lost.tl",
    by = { "^cosmic sql%f[%W]", "^cosmic %S*lost%.tl" }, when = function(now: Now): boolean
      return now.star == "?"
    end },
  { name = "name", words = "It has no name. Write yours before the first comma of its line, and save.", line = "edit stars.csv",
    by = { DRAW }, when = function(now: Now): boolean
      return now.star ~= "" and now.has["sky.tl"] == true
    end,
    did = function(now: Now): boolean return now.star ~= "" and now.star ~= "?" end, after = "There you are, {star}.\n\n" .. PLAINLY, shows = "star" },
  { name = "notes", words = "Someone was here before you, and kept notes.", line = "cosmic notes.tl", by = { "^cosmic %S*notes%.tl" },
    when = function(now: Now): boolean
      return now.has["notes.tl"] == true and not (now.has["notes.db"] == true)
    end },
  { name = "word", words = "You did all that they asked for, but one thing. Leave them a word, between quotes.", line = 'cosmic notes.tl "Its name is {star}"', by = { "^cosmic notes%.tl%s+%S", "^cosmic %./notes%.tl%s+%S" },
    when = function(now: Now): boolean
      return now.told and now.has["notes.db"] == true and now.star ~= "" and now.star ~= "?"
    end,
    after = "It is written down in a database, notes.db, and stands there the next time that the program runs." },
  { name = "repl", words = "How much brighter than the pole star is {star}? Ask the language itself.", line = "cosmic repl",
    below = "In it, enter `2.512 ^ (1.98 - 0.85)`, and then `exit()`.", by = { "^cosmic repl", "^repl" } },
  { name = "reply", words = "Someone has answered you.", line = "cat reply.txt", by = { "^cat reply%.txt" }, when = function(now: Now): boolean
    return now.answer
  end },
  { name = "ring", words = "Would {star} look good with a ring? The program that draws the sky can give it one: near its top, change false to true, and press Run.",
    line = "edit sky.tl", by = { DRAW }, when = function(now: Now): boolean
      return now.ring ~= "" and now.star ~= "" and now.star ~= "?"
    end,
    did = function(now: Now): boolean
      return now.ring == "true" and now.star ~= "" and now.star ~= "?"
    end, after = "It suits {star}.", shows = "star" },
  { name = "signal", brings = "^%.?[ns]ig", words = "Something near {star} blinks. Each light was written down, and how long it was dark after it.", line = "head signal.csv", by = { "signal%.csv", READ },
    when = function(now: Now): boolean
      return now.star ~= "" and now.star ~= "?" and now.replied
    end },
  { name = "count", brings = "^signal%.csv", words = "Stars do not blink like that. How many kinds of light are there?", line = 'cosmic sql "SELECT light, count(*) AS times FROM signal GROUP BY light" signal.csv',
    by = { "^cosmic sql.*signal%.csv", READ }, when = function(now: Now): boolean
      return now.replied and now.star ~= "?"
    end,
    after = "Short ones and long ones, and no others. That is no star. That is somebody with a lamp." },
  { name = "read", brings = "^signal", words = "A program here can read lamps.", line = "cosmic signal.tl", by = { READ }, when = function(now: Now): boolean
    return now.replied and now.star ~= "?"
  end },
  { name = "letter", brings = "^signal", words = "One letter it does not know, and shows its lights as they are. Which letter is it? Add it to the table, as the others are, and press Run.", line = "edit signal.tl",
    by = { "^cosmic %S*signal%.tl" }, when = function(now: Now): boolean
      return now.replied and now.star ~= "?"
    end,
    did = function(now: Now): boolean return now.reads end, after = "Wren. So that is who was here before you." },
  { name = "place", words = "They told you where they are. Put them on the map.", line = "echo 'Wren,,10,-38,1.2' >> stars.csv && cosmic sky.tl", by = { DRAW },
    when = function(now: Now): boolean return now.reads and now.has["sky.tl"] == true end, did = function(now: Now): boolean
      return now.wren ~= ""
    end,
    after = "There they are. They were next to you all the time.", shows = "both" },
  { name = "answer", but = "%.csv%s*$", brings = "^signal", words = "They have waited long. {star} can be a lamp, too: write what you like.", line = 'cosmic signal.tl "Hello Wren"', by = { "^cosmic %S*signal%.tl%s+%S" },
    when = function(now: Now): boolean return now.wren ~= "" and now.has["sky.svg"] == true end, did = function(now: Now): boolean
      return now.wren ~= ""
    end,
    shows = "both", lasts = 19000 },
  { name = "back", brings = "^answer", words = "Something blinks back. That was written down, too.", line = "cosmic signal.tl answer.csv", by = { "^cosmic %S*signal%.tl%s+%S*answer%.csv" }, when = function(now: Now): boolean
    return now.wren ~= ""
  end },
  { name = "join", words = "Two stars, and no constellation has them. Give them one: write its name between the first two commas, in the line of {star} and in Wren's, which is the last, and save.", line = "edit stars.csv", by = { DRAW },
    when = function(now: Now): boolean
      return now.wren ~= "" and now.star ~= "" and now.star ~= "?"
    end, did = function(now: Now): boolean
      return now.joined ~= ""
    end,
    after = "{joined}. It goes from one of you to the other.", shows = "both" },
  { name = "card", brings = "^postcard", words = "Make a postcard of it.", line = "cosmic postcard.tl", by = { "^cosmic %S*postcard%.tl" }, when = function(now: Now): boolean
    return now.joined ~= "" and now.has["sky.svg"] == true
  end,
    after = "It has a back: `open postcard.html`\n\n{last} The sky is yours, and so is every program that drew it.\n\nThe machine goes on. `cosmic lock` keeps all of this behind a passkey. `guide` shows more. `open chat` brings an AI agent, with a key of yours. `guide home` puts cosmic on your computer." },
  { name = "lock", door = true, words = "All of this is yours to keep. A passkey can lock it, so that only you open it again.", line = "cosmic lock",
    by = { "^cosmic lock%s*$" }, when = function(now: Now): boolean return not now.locked end },
  { name = "docs", door = true, words = "What else could you draw? How to do it is written down, as all is that cosmic can do.", line = "cosmic docs Svg", by = { "^cosmic docs" } },
  { name = "guide", door = true, words = "All of this is one file, and it runs on your computer, too.", line = "guide home", by = { "^guide" } },
  { name = "git", door = true, words = "What others wrote can live here, too. You can send it back changed.", line = "git clone https://github.com/octocat/Hello-World",
    by = { "^git clone", "^cosmic git clone" }, after = "It is yours to change. cd goes in, and git diff shows what you did." },
  { name = "agent", door = true, words = "Someone here writes programs: an AI agent. They work with a key of yours, for OpenRouter, Anthropic or OpenAI.", line = "cosmic key openrouter", by = { "^cosmic key %l", "^cosmic agent key %l" },
    when = function(now: Now): boolean return not now.model end, did = function(now: Now): boolean
      return now.model
    end,
    after = "They are listening: `open chat`. Ask them for a moon beside {star}." },
  { name = "terminal", door = true, words = "One terminal is rarely enough.", line = "terminal", by = { "^terminal" } },
  { name = "tailnet", door = true, words = "There are other machines out here. Some may be yours.", line = "cosmic tailscale up", by = { "^cosmic tailscale up" },
    when = function(now: Now): boolean return not now.up end, after = "There they are: `machines`" },
  { name = "serve", door = true, words = "They can see your files, too, if you let them.", line = "cosmic tailscale serve on", by = { "^cosmic tailscale serve on" },
    when = function(now: Now): boolean return now.up end },
  { name = "install", door = true, words = "This place can have a window of its own, and stay when the network goes.", line = "install", by = { "^install$" },
    when = function(now: Now): boolean return now.offered and not now.fresh end },
}

--- The status of a program that the checker refused.
local REFUSED <const> = 4

--- The number of the step called `name`.
local function numbered(name: string): integer
  for at, step in ipairs(STEPS) do
    if step.name == name then return at end
  end
  error("no step is called " .. name)
end

--- The number of the step that ends the story; those after it are doors.
local STORY <const> = numbered("card")
local LOCK <const>, NAME <const>, REPLIED <const>, JOIN <const> = numbered("lock"), numbered("name"), numbered("reply"), numbered("join")

--- How many stars the story has.
local STARS <const> = (function(): integer
  local count = 0
  for _, step in ipairs(STEPS) do
    if not (step.door == true) then count = count + 1 end
  end
  return count
end)()

--- What is said once after a line that is no step: its name, its pattern, and the words.
local ASIDES <const>: {{string}} = {
  { "committed", "^git commit", "Only this tab has that. To send it: `cosmic key github`, then `git pr`" },
  { "tunneled", "^cosmic wireguard up", "You are inside. `cosmic wireguard status`" },
  { "sends", "^cosmic key github$", "Your git can send now: `git push`, or `git pr`" },
  { "finished", "^cosmic %S*lost%.tl", "You finished what they began." },
  { "thirteen", "^cat %S*%.night%-13$", "That one was not in the notes." },
}

--- What answers someone who only tries a word that is no command.
local TRIED <const>: {string: string} = {
  hello = "Hello.", hi = "Hello.",
  who = "I write in italics, and keep the lights on.", ["who are you"] = "I write in italics, and keep the lights on.",
  look = "It is dark between the stars, and quiet.", ["look up"] = "It is dark between the stars, and quiet.",
  xyzzy = "Nothing happens. It was worth a try.",
  sudo = "There is nobody above you here.",
}

--- The note that `line` leaves with notes.tl, for a letter to quote, or "". Only a line that is nothing but one plain
--- note counts: what the shell would change, or what runs beside it, is not what the visitor wrote.
local function noted(line: string): string
  local text = line:match("^%s*cosmic notes%.tl[ \t]+(.-)%s*$") or line:match("^%s*cosmic %./notes%.tl[ \t]+(.-)%s*$") or ""
  local words = text:match('^"([^"\\$`%c]+)"$') or text:match("^'([^'%c]+)'$") or text:match("^[%w\128-\255][%w\128-\255 ,.:-]*$") or ""
  return if #words > 200 or utf8.len(words) == nil then "" else words end
end

local QUERY <const> = 'cosmic sql "SELECT hours, degrees FROM stars WHERE constellation IS NULL" stars.csv'

--- `name` with no control character and no backquote, which begins a link.
local function plain(name: string): string
  return (name:gsub("[%c`]", ""))
end

--- `words` with `star`, the name that the visitor gave, for each `{star}`. A name is any text of a file: it brings no
--- control character into a terminal, and no link.
local function called(words: string, star: string): string
  local name = plain(star)
  if name == "" or name == "?" or #name > 40 then name = "your star" end
  return (words:gsub("{star}", { ["{star}"] = name }))
end

--- The first cell of `line`, a line of a CSV file.
local function first_cell(line: string): string
  if line:sub(1, 1) ~= '"' then return line:match("^[^,]*") or "" end
  -- A quote in a cell is written twice.
  local text = line:sub(2):gsub('""', "\0"):match('^[^"]*') or ""
  return (text:gsub("%z", '"'))
end

--- The cell `at` of `line`, a line of a CSV file, without the blanks around it, or `whole`.
local function cell(line: string, at: integer, whole?: boolean): string
  for _ = 2, at do
    -- A quote in a cell is written twice, and what ends the cell comes after them.
    local plainly = line:gsub('""', "  ")
    local comma = if line:sub(1, 1) == '"' then plainly:find('",', 2, true) else line:find(",", 1, true) end
    if comma == nil then return "" end
    line = line:sub(comma + (if line:sub(1, 1) == '"' then 2 else 1 end))
  end
  local text = first_cell(line)
  return if whole == true then text else text:match("^%s*(.-)%s*$") or "" end
end

--- `line` as a link that writes it at the prompt.
local function typed(line: string): string
  return "\27]8;;type:\a" .. line .. "\27]8;;\a"
end

--- `words` with such a link for each line in `backquotes`.
local function linked(words: string): string
  return (words:gsub("`([^`]+)`", typed))
end

--- A first scene: the title of the browser's tab, the first words, and the name of the step they speak of.
local record Scene
  title: string
  motd: string
  first: string
end

local PLAIN <const>: Scene = { title = "cosmic", first = "ls", motd = "A small machine, somewhere in the dark.\n\nType \27]8;;type:\als\27]8;;\a to look around, or \27]8;;type:\ahint\27]8;;\a when you are lost.\n\n" }

-- The addresses that read as a sentence, such as use.cosmic.as/your-database: the same desktop and the same files, with
-- other first words. cards.mjs reads them here, for the previews.
local SCENES <const>: {string: Scene} = {
  -- The plain address, with a store that begins anew in each tab of the browser (app.js).
  ["your-fresh-start"] = { title = PLAIN.title, first = PLAIN.first,
    motd = "A small machine, somewhere in the dark. In another tab, it has never met you.\n\nType \27]8;;type:\als\27]8;;\a to look around, or \27]8;;type:\ahint\27]8;;\a when you are lost.\n\n" },
  ["your-terminal"] = { title = "cosmic as your terminal", first = "ls", motd = "A whole machine, in one tab.\n\nType \27]8;;type:\als\27]8;;\a to look around, or \27]8;;type:\ahint\27]8;;\a when you are lost.\n\n" },
  ["your-database"] = { title = "cosmic as your database", first = "sql",
    motd = 'Every file here is a table. In one of them, a star belongs nowhere.\n\nType: \27]8;;type:\acosmic sql "SELECT hours, degrees FROM stars WHERE constellation IS NULL" stars.csv\27]8;;\a\n\nOr \27]8;;type:\ahint\27]8;;\a, when you are lost.\n\n' },
  ["your-tailnet-client"] = { title = "cosmic as your tailnet client", first = "tailnet",
    motd = "There are other machines out here. Some may be yours.\n\nType: \27]8;;type:\acosmic tailscale up\27]8;;\a\n\nOr \27]8;;type:\ahint\27]8;;\a, when you are lost.\n\n" },
  ["your-wireguard-client"] = { title = "cosmic as your WireGuard client", first = "",
    motd = "A private network, and no program to install.\n\nDrop a WireGuard config here, home.conf say. On a machine that reaches its Endpoint:\n\n  cosmic wireguard relay --token-file relay.token --origin https://use.cosmic.as ENDPOINT\n\nThen type: \27]8;;type:\acosmic wireguard up home.conf --relay=wss://YOUR-RELAY/\27]8;;\a\n\nOr \27]8;;type:\ahint\27]8;;\a, when you are lost.\n\n" },
  -- A trial: the prompt takes words for the agent too (static/desktop/prompt.js).
  ["your-prompt"] = { title = "cosmic as your prompt", first = "agent",
    motd = "One prompt, for commands and for plain words.\n\nType a command, \27]8;;type:\als\27]8;;\a say. For words, it needs a key first: \27]8;;type:\acosmic key openrouter\27]8;;\a (or anthropic, or openai)\n\n" },
  ["your-agent"] = { title = "cosmic as your agent", first = "agent",
    motd = "Someone here writes programs. They need a key.\n\nType: \27]8;;type:\acosmic key openrouter\27]8;;\a (or anthropic, or openai)\n\nOr \27]8;;type:\ahint\27]8;;\a, when you are lost.\n\n" },
}

--- The first names of these addresses, which links still use.
local FORMER <const>: {string: string} = { ["a-terminal"] = "your-terminal", ["a-database"] = "your-database",
  ["a-tailnet-client"] = "your-tailnet-client", ["a-wireguard-client"] = "your-wireguard-client", ["an-agent"] = "your-agent" }

--- What /your-database says where no star is without a name.
local TABLES <const> = 'Every file here is a table.\n\nType: \27]8;;type:\acosmic sql "SELECT name, magnitude FROM stars" stars.csv\27]8;;\a\n\nOr \27]8;;type:\ahint\27]8;;\a, when you are lost.\n\n'

--- The samples as earlier versions brought them, by their hashes.
local FORMER_SAMPLES <const>: {string: string} = {
  ["fded01f0093558c28964402302eba95de6d929b6515bd92ac822a181b4e63416"] = "stars.csv",
  ["aafb26bccfb2f095660006b1a49e50d1a0e45dd05f6c97f0a397b9a03b9e1af3"] = "lost.tl",
  ["0184291bfd659aed18504c1234dff5f7cc46e83ddc9d16bea6c2e0ac00971320"] = "notes.tl",
  ["ab2f22195e11b760d440c4b7c8c9c03c92b1213351f048c865ba2bdff8b8e62c"] = "sky.tl",
  ["9b47d5619366148e3665b849b6bb4c0c182dc6bc6fc8175b3a6cd743d383acf7"] = "sky.tl",
  ["c2a9beaba735dc37492661b2502cb0849d8c894bf8678e8e8801aae63b4af4d4"] = "notes.tl",
}

local HELP <const> = [==[
hint                            what to try next
ls  cat  cp  mv  rm  grep  sed      files, as on Linux   (help all)
open  edit                      a window for a file, or for a site
cosmic image                    a picture, right here          (drop one, or paste it)
terminal                        another one of these
guide                           a way through, one line at a time

cosmic FILE.tl                  run a program
cosmic help                     all that cosmic does
cosmic repl                     try Teal, a line at a time
cosmic docs "what you want"     find how
git clone URL                   someone's code, to change       (cosmic key github)
open chat                       someone who writes programs   (cosmic key openrouter)
open agent                      one more of them, with a chat of its own
cosmic tailscale up             your other machines
cosmic wireguard up FILE        a network of WireGuard's       (--relay=wss://…)
cosmic lock                     a lock that only your passkey opens

files  machines  log            more windows
]==]

--- `sky.svg` in the terminal's directory is the sky, where there is one.
local class Story
  keys: Home.Keys
  files: Home.Files
  --- The names of what was done, and of what else is to be known: "here", "mute", "open", "said-NAME"
  --- for what a message told of, and "offer-NAME" for the step that was offered last.
  mut seen: mut {string: boolean}
  --- The step that was offered last, and whether `hint` gave it.
  mut offered: integer
  --- sky.tl as it came.
  mut came: string
  mut hinted: boolean
  --- What the last line did to the sky that is to be seen: [`Step.shows`], or "".
  mut shows: string
  mut lasts: integer
  --- The way on after the name was written has been told.
  mut saved: boolean
  --- So has the one after the constellation was.
  mut together: boolean
  --- The files that the last request wrote, which the programs that run do not have yet.
  mut wrote: mut {string}

  function save(self): (true) | (nil, Failure)
    local names: mut {string} = {}
    for name in pairs(self.seen) do
      if name:find("^offer%-") == nil then names[#names + 1] = name end
    end
    if self.offered > 0 then names[#names + 1] = "offer-" .. STEPS[self.offered]!.name end
    table.sort(names)
    return self.keys:write("secret.seen", table.concat(names, " "))
  end

  --- The numbers of the steps that are done.
  function lit(self): Json.Value
    local out: mut {Json.Value} = {}
    for i, step in ipairs(STEPS) do
      if self.seen[step.name] == true then out[#out + 1] = i end
    end
    return Json.array(out)
  end

  --- A file's text, or "".
  function text(self, path: string): string
    local body = self.files:read(path)
    return body or ""
  end

  function put(self, path: string, body: string): (true) | (nil, Failure)
    self.wrote[#self.wrote + 1] = path
    return self.files:write(path, body, if path:find("%.csv$") ~= nil then "text/csv" elseif path:find("%.svg$") ~= nil then "image/svg+xml" else "text/plain; charset=utf-8" end)
  end

  function now(self, ask: Ask): (Now) | (nil, Failure)
    local list, why = self.files:list()
    if list == nil then return nil, why end
    local has: mut {string: boolean} = {}
    for _, file in ipairs(list) do
      has[file.path] = true
    end
    local star, wren, joined, sky = "", "", "", self:text("sky.tl")
    local figure, other = "", ""
    for line in self:text("stars.csv"):gmatch("[^\r\n]+") do
      if line:find(",11.90,-49.50,", 1, true) ~= nil then
        star, figure = cell(line, 1), cell(line, 2, true)
        if star == "" then star = "?" end
      elseif cell(line, 3) == "10" and cell(line, 4) == "-38" then
        wren, other = cell(line, 1), cell(line, 2, true)
      end
    end
    if figure == other then joined = figure end
    return { replied = self.seen["reply"] == true or self.seen["answered"] == true or (self.seen["word"] == true and has["reply.txt"] == true), wren = wren, joined = joined, reads = self.seen["letter"] == true or self:text("signal.tl"):find("%f[%w]H%f[%W][\"'%]]*%s*=%s*[\"']%.%.%.%.[\"']") ~= nil, model = ask["model"] == true, up = ask["up"] == true, locked = ask["locked"] == true, offered = ask["offered"] == true, fresh = ask["fresh"] == true, has = has,
      changed = has["sky.tl"] == true and sky ~= self.came, ring = sky:match("local RING <const>: boolean = (%l+)") or "", star = star, told = self.seen["told-notes"] == true,
      answer = self.seen["word"] == true and star ~= "" and star ~= "?" and (self.seen["answered"] == true or not (has["reply.txt"] == true)) }
  end

  --- What the letter says of the note that the visitor left, as lines of their own, or "".
  function quoted(self): string
    local note = self.keys:read("secret.story.word")
    if not (note is string) or note == "" then return "" end
    local asks = note:find("?", 1, true) ~= nil
    return '\nYou wrote: "' .. note .. '" ' .. (if asks then "That is a question for a lamp, and not for paper." else "I read it twice." end) .. "\n"
  end

  --- The number of the first step after `from` that is still to be done and can be, or 0. `unsaid`: that no message has
  --- told of either.
  function next(self, now: Now, from: integer, unsaid: boolean): integer
    for i = 1, #STEPS do
      local at = ((from + i - 1) % #STEPS) + 1
      local step = STEPS[at]!
      local when = step.when
      if not (self.seen[step.name] == true) and not (unsaid and self.seen["said-" .. step.name] == true) and (when == nil or when(now)) then
        return at
      end
    end
    return 0
  end

  --- Makes the place in sky.svg blink from which the signal comes, until the sky is drawn anew.
  function blink(self)
    local picture = self:text("sky.svg")
    -- A picture that sky.tl did not draw has no such place.
    if picture:find('viewBox="0 0 960 520"', 1, true) == nil or picture:find("</svg>%s*$") == nil or picture:find('id="lamp"', 1, true) ~= nil then
      return
    end
    local _, _ = self:put("sky.svg", (picture:gsub("</svg>%s*$", LAMP)))
  end

  --- The words of step `at`, and its line.
  function offer(self, at: integer, now: Now): string
    local step = STEPS[at]!
    self.offered, self.hinted = at, false
    self.seen["said-" .. step.name] = true
    local words, line = step.words, step.line
    if step.name == "lock" and now.fresh then
      words = "A passkey can lock all of this, so that only you open it. This place goes when you close its tab, and the lock goes with it."
    elseif step.name == "sql" and not (now.has["lost.tl"] == true) then
      words, line = "You can ask the list of stars yourself.", QUERY
    elseif step.name == "name" and now.star ~= "?" then
      words, line = "It has a name now. Draw again.", "cosmic sky.tl"
    elseif step.name == "place" and now.wren ~= "" then
      words, line = "They are in the file now. Draw it.", "cosmic sky.tl"
    elseif step.name == "join" and now.joined ~= "" then
      words, line = "They are together now. Draw it.", "cosmic sky.tl"
    elseif step.name == "word" and now.star:find("^[%w \128-\255-]+$") == nil then
      line = 'cosmic notes.tl "It has a name now"'
    elseif step.name == "reply" and not (self.seen["answered"] == true and now.has["reply.txt"] == true) then
      local mended = if self.seen["finished"] == true then "You mended both." elseif not (now.has["lost.tl"] == true) then "The star has its name now." else "The star has its name now. The letter is still yours to find, in lost.tl." end
      local ok, _ = self:put("reply.txt", (REPLY:gsub("{%l+}", { ["{mended}"] = mended, ["{word}"] = self:quoted(), ["{star}"] = called("{star}", now.star) })))
      if ok ~= nil then
        self.seen["answered"] = true
        local _, _ = self.keys:write("secret.story.word", "")
      end
    end
    -- What the next steps speak of comes with them. A file of that name that is the visitor's own stays.
    for path, body in pairs(Sequel) do
      if step.brings ~= nil and path:find(step.brings!) ~= nil and not (now.has[path] == true) then
        local _, _ = self:put(path, body)
      end
    end
    if step.name == "signal" then self:blink() end
    if step.name == "place" and now.wren == "" and self:text("stars.csv"):find("[^\r\n]$") ~= nil then
      line = "echo >> stars.csv && " .. line
    end
    words, line = called(words, now.star), called(line, now.star)
    local below = step.below
    return linked(words) .. "\n\n    " .. typed(line) .. "\n" .. (if below ~= nil then "\n" .. linked(below) .. "\n" else "" end)
  end

  --- What `line`, which ended with `status`, did: the words that follow it, or "".
  function after(self, line: string, status: integer, now: Now): string
    local said: mut {string} = {}
    local follows = false
    local tried = if status == 127 then TRIED[(line:lower():gsub("[%p%s]+$", ""):gsub("^%s+", ""))] or (if line:find("^%s*sudo%s") ~= nil then TRIED["sudo"] else nil end) else nil end
    if tried ~= nil then said[1] = tried end
    for part in line:gmatch("[^;&|]+") do
      local typed_part = part:match("^%s*(.-)%s*$") or ""
      for at, step in ipairs(STEPS) do
        local does = false
        for _, pattern in ipairs(step.by) do
          does = does or typed_part:find(pattern) ~= nil
        end
        local but = step.but
        does = does and (but == nil or typed_part:find(but) == nil)
        local did = step.did
        if does and not (self.seen[step.name] == true) and (status == 0 or (step.failed == true and status == REFUSED)) and (did == nil or did(now)) then
          self.seen[step.name] = true
          -- Whose notes are older than the story read no words of anybody else in them.
          if step.name == "notes" and not (self.seen["old-notes"] == true) then
            self.seen["told-notes"], now.told = true, true
          end
          -- The first half goes on for whoever is in it. What comes later leads on where it was the one that was offered.
          if (at == self.offered and at ~= STORY) or at <= NAME then
            follows = true
            self.offered = at
          end
          local words = step.after
          if step.name == "check" and status ~= 0 then
            words = "It never began: cosmic reads a whole program before any of it runs, and says how to mend it."
          end
          if step.name == "name" and now.fresh and words ~= nil then
            words = words:gsub("your files stay in this browser", "your files stay in this tab, and go with it")
          end
          if words ~= nil then
            said[#said + 1] = linked(called((words:gsub("{last}", if self:dark() == 0 then ("That was the last star of %d."):format(STARS) else "That is where the story ends, and some stars are dark still: `hint` knows of them." end):gsub("{joined}", { ["{joined}"] = plain(now.joined) })), now.star))
          end
          if step.shows ~= nil then self.shows, self.lasts = step.shows, step.lasts or 0 end
          if follows and not (step.door == true) and not (self.seen["counted"] == true) then
            self.seen["counted"] = true
            local first = true
            for _, other in ipairs(STEPS) do
              first = first and (other.name == step.name or not (self.seen[other.name] == true))
            end
            if first then
              said[#said + 1] = ("A star is lit in your sky, the first of %d. Each thing that you find lights one."):format(STARS)
            end
          end
        end
      end
      for _, aside in ipairs(ASIDES) do
        if status == 0 and typed_part:find(aside[2]!) ~= nil and not (self.seen[aside[1]!] == true) then
          self.seen[aside[1]!] = true
          said[#said + 1] = linked(aside[3]!)
        end
      end
      -- Who goes on without a passkey, or cannot make one, is not held up: `hint` speaks of it again.
      if status ~= 0 and typed_part:find("^cosmic lock") ~= nil and self.offered == LOCK then
        follows = true
      end
      if status == REFUSED and typed_part:find(DRAW) ~= nil and now.changed and not (self.seen["refused"] == true) then
        self.seen["refused"] = true
        said[#said + 1] = "The sky is as it was: cosmic reads a whole program before any of it runs. Mend it, and run it again."
      end
    end
    local note = if status == 0 and self.seen["told-notes"] == true and not (self.seen["answered"] == true) then noted(line) else "" end
    local kept = self.keys:read("secret.story.word")
    if note ~= "" and (kept == false or kept == "") then
      local _, _ = self.keys:write("secret.story.word", note)
    end
    if self.seen["mute"] == true then return "" end
    local at = if follows then self:next(now, self.offered, false) else 0 end
    -- Behind a door the story goes on, for whoever is in the midst of it.
    if at > STORY and self.seen["name"] == true then
      local story = self:next(now, 0, false)
      if story <= STORY and story ~= self.offered then at = story end
    end
    if at ~= 0 then
      said[#said + 1] = self:offer(at, now)
      -- Its words name `hint` as the way on.
      self.hinted = at == LOCK
    end
    if #said == 0 then return "" end
    return "\n" .. (table.concat(said, "\n"):gsub("\n*$", "")) .. "\n\n"
  end

  --- Where the name `star` stands in the picture sky.svg, as parts of its width and height, or an empty list.
  function where(self, star: string): Json.Value
    local picture = self:text("sky.svg")
    local width, height = picture:match('viewBox="0 0 ([%d.]+) ([%d.]+)"')
    local wide, tall = tonumber(width or ""), tonumber(height or "")
    if wide == nil or tall == nil or wide <= 0 or tall <= 0 then return Json.array({}) end
    for attributes, words in picture:gmatch("<text([^>]*)>([^<]*)</text>") do
      local x, y = tonumber(attributes:match(' x="([%d.]+)"') or ""), tonumber(attributes:match(' y="([%d.]+)"') or "")
      local name = words:gsub("&(%w+);", { lt = "<", gt = ">", quot = '"', apos = "'", amp = "&" }):gsub("&#39;", "'"):match("^%s*(.-)%s*$")
      if name == star and x ~= nil and y ~= nil then return Json.array({ x / wide, y / tall }) end
    end
    return Json.array({})
  end

  --- The place in the middle between two stars, or an empty list.
  function between(self, one: string, other: string): Json.Value
    local a, b = Json.array_of(self:where(one)), Json.array_of(self:where(other))
    if a == nil or b == nil then return Json.array({}) end
    local ax, ay, bx, by = a[1], a[2], b[1], b[2]
    if ax is number and ay is number and bx is number and by is number then
      return Json.array({ (ax + bx) / 2, (ay + by) / 2 })
    end
    return Json.array({})
  end

  --- How many stars of the story are not lit.
  function dark(self): integer
    local count = 0
    for _, step in ipairs(STEPS) do
      if not (self.seen[step.name] == true) and not (step.door == true) then count = count + 1 end
    end
    return count
  end

  --- What `hint` answers. Asked twice, it goes on to another.
  function hint(self, now: Now): string
    local before = math.max(self.offered, 1)
    local at = self:next(now, if self.hinted then before else before - 1 end, false)
    -- Whoever stands at a door hears of the story first, where it goes on.
    local story = if before > STORY and not self.hinted then self:next(now, 0, false) else 0 end
    if story ~= 0 and story <= STORY then at = story end
    local dark = self:dark()
    if at == 0 then return "Every star that can be lit is lit.\n" end
    local words = self:offer(at, now)
    self.hinted = true
    return ("%s\nEach thing you find lights a star: %d of %d.\n"):format(words, STARS - dark, STARS)
  end

  --- What `wall` writes when the hands rest, at `time`, or "". A step of the story that is on the screen already is not
  --- said again: whoever leaves it lying hears of `hint` once, and then of the doors.
  function wall(self, now: Now, time: string): string
    if self.seen["mute"] == true then return "" end
    local told, place = self.seen["told"] == true, self.offered
    -- Nobody breaks in between the first name and the last star.
    if told and self.seen["name"] == true and not (self.seen["card"] == true) then return "" end
    local waits = place > 0 and place <= STORY and self.seen["said-" .. STEPS[place]!.name] == true
    local at = if waits and not told then 0 else self:next(now, if waits then STORY else math.max(place, 1) - 1 end, true) end
    if (at == 0 and told) or (waits and at <= STORY and at ~= 0) then return "" end
    local words = ""
    if at ~= 0 then
      words = self:offer(at, now)
      if waits then self.offered = place end
    end
    local quiet = if told then "" else linked("Lost? `hint` shows the way. `mesg n`, and it is quiet here.") .. "\n" end
    self.seen["told"] = true
    return ("\nBroadcast message from cosmic (somewhere) (%s):\n\n%s%s%s\n"):format(time, words, if words ~= "" and quiet ~= "" then "\n" else "" end, quiet)
  end

  --- What the page shows first: the words of its address `address`, the help, and the stars that are lit. A first visit gets
  --- the files, and so does the first at an address of its own, whose words speak of them. What cannot be kept is no
  --- reason to show nothing: `why` tells the log.
  function arrive(self, address: string): Ask
    local name = FORMER[address] or address
    local scene = SCENES[name] or PLAIN
    local list, why = self.files:list()
    local bad: Failure? = if list == nil then why else nil end
    -- `rm *` leaves a file whose name begins with a dot, and is meant as all of them.
    local bare = list ~= nil
    for _, file in ipairs(list or {}) do
      if file.path ~= ".night-13" then bare = false end
    end
    local at_name = "at-" .. name
    local named = SCENES[name] ~= nil and not (self.seen[at_name] == true)
    for former, now_called in pairs(FORMER) do
      if now_called == name and self.seen["at-" .. former] == true then named = false end
    end
    if bare or named then
      local ok, trouble = self:bring()
      if ok == nil then bad = trouble end
    end
    if not (self.seen["story"] == true) then
      -- An older version kept a name here also where it had only told of the thing.
      for _, step in ipairs(STEPS) do
        if self.seen[step.name] == true then
          self.seen[step.name] = nil
          if step.name ~= "lock" then self.seen["said-" .. step.name] = true end
        end
      end
      self.came = self:text("sky.tl")
      local ok, trouble = self.keys:write("secret.story.sky", self.came)
      if ok == nil then bad = trouble end
      self.seen["story"] = true
    end
    -- Their own files stay. A sample that is as it came makes way for the one of today.
    for hash, path in pairs(FORMER_SAMPLES) do
      local held = self.files:read(path)
      if held ~= nil and Hash.hex_sha256(held) == hash then
        local ok, trouble = self:put(path, Samples[path]!)
        if ok == nil then bad = trouble end
        if path == "sky.tl" then
          self.came = Samples[path]!
          local kept, lost = self.keys:write("secret.story.sky", self.came)
          if kept == nil then bad = lost end
        end
        if path == "notes.tl" and self.files:read("notes.db") ~= nil then
          self.seen["old-notes"] = true
        end
      end
    end
    self.seen["here"] = true
    if named then self.seen[at_name] = true end
    for at, step in ipairs(STEPS) do
      if step.name == scene.first and not (self.seen[step.name] == true) and (named or self.offered == 0) then
        self.offered = at
        self.seen["said-" .. step.name] = true
      end
    end
    local now, _ = self:now({})
    -- Who left a word and comes back finds the answer.
    local back = ""
    if now ~= nil and now.answer and not (self.seen["reply"] == true) and not (self.seen["said-reply"] == true) and not (self.seen["mute"] == true) then
      back = "\nSomeone was here while you were away.\n\n    " .. typed("cat reply.txt") .. "\n\n"
      self:offer(REPLIED, now)
    end
    local ok, trouble = self:save()
    if ok == nil then bad = trouble end
    local motd = if scene.first == "sql" and (now == nil or now.star ~= "?") then TABLES else scene.motd end
    return { name = name, title = scene.title, motd = motd, back = back, help = HELP, lit = self:lit(), of = STARS, why = if bad ~= nil then bad.message else "" end }
  end

  --- Writes the samples that are not here.
  function bring(self): (true) | (nil, Failure)
    for path, body in pairs(Samples) do
      if self.files:read(path) == nil then
        local ok, why = self:put(path, body)
        if ok == nil then return nil, why end
        if path == "sky.tl" then
          self.came = body
          local kept, trouble = self.keys:write("secret.story.sky", body)
          if kept == nil then return nil, trouble end
        end
      end
    end
    return true
  end

  --- Answers the page's request `story`: `about` is "arrive", "line", "hint", "rest", "bring" or "word".
  function act(self, ask: Ask): (Ask) | (nil, Failure)
    self.wrote = {}
    local about, name, line, status, time = ask["about"], ask["name"], ask["line"], ask["status"], ask["time"]
    if about == "arrive" then return self:arrive(if name is string then name else "" end) end
    if about == "bring" then
      local ok, why = self:bring()
      if ok == nil then return nil, why end
      return { wrote = Json.array(self.wrote) }
    end
    if about == "word" then
      -- One of the page's own: `on` sets or ends it.
      if not (name is string) then return nil, Failure.new("word takes a name") end
      local on = ask["on"]
      if on is boolean then
        if on then self.seen[name] = true else self.seen[name] = nil end
        local ok, why = self:save()
        if ok == nil then return nil, why end
      end
      return { is = self.seen[name] == true }
    end
    local now, why = self:now(ask)
    if now == nil then return nil, why end
    local say, shows = "", ""
    if about == "hint" then
      say = self:hint(now)
    elseif about == "line" then
      say = self:after(if line is string then line else "" end, if status is integer then status else 0 end, now)
      shows, self.shows = self.shows, ""
    elseif about == "saved" then
      -- The name stands in the file, and the way on is another line.
      local waits = self.offered == NAME and not (self.seen["name"] == true) and not (self.seen["mute"] == true)
      if waits and now.star == "?" then
        say = "\nThe star has no name yet. Its line is the second, and begins with a comma: write the name before that one.\n\n"
      elseif waits and now.star ~= "" and not self.saved then
        self.saved = true
        say = "\n" .. self:offer(NAME, now) .. "\n"
      elseif self.offered == JOIN and not (self.seen["join"] == true) and not (self.seen["mute"] == true) and now.joined ~= "" then
        if not self.together then say = "\n" .. self:offer(JOIN, now) .. "\n" end
        self.together = true
      elseif self.offered == JOIN and not (self.seen["join"] == true) and not (self.seen["mute"] == true) and now.wren ~= "" then
        self.together = false
        say = "\nNot yet: the constellation has to be the same in both lines, letter for letter. Wren's line is the last one.\n\n"
      end
    elseif about == "rest" then
      say = self:wall(now, if time is string then time else "" end)
    else
      return nil, Failure.new("no such part of the story")
    end
    local ok, bad = self:save()
    if ok == nil then return nil, bad end
    local wrote = Json.array(self.wrote)
    if shows == "" then
      return { say = say, lit = self:lit(), wrote = wrote, named = now.star ~= "" and now.star ~= "?" and (self.offered ~= JOIN or now.joined ~= "") }
    end
    return { say = say, lit = self:lit(), wrote = wrote, shows = shows, lasts = self.lasts, star = if shows == "sky" then Json.array({}) elseif shows == "star" then self:where(now.star) else self:between(now.star, now.wren) end }
  end
end

local record Module
  type Story = Story
end

--- The story as `keys` and `files` have it.
function Module.open(keys: Home.Keys, files: Home.Files): Story
  local seen: mut {string: boolean} = {}
  local held = keys:read("secret.seen")
  if held is string then
    for name in held:gmatch("%S+") do
      seen[name] = true
    end
  end
  local came = keys:read("secret.story.sky")
  local story: Story = { keys = keys, files = files, seen = seen, offered = 0, hinted = false, shows = "", lasts = 0, saved = false, together = false, wrote = {}, came = if came is string then came else "" end }
  for at, step in ipairs(STEPS) do
    if seen["offer-" .. step.name] == true then story.offered = at end
  end
  return story
end

return Module
