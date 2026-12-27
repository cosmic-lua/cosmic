# desktop apps

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

The desktop of use.cosmic.as, which `cosmic desktop` serves too, runs in a
browser tab. Its windows can be programs of yours. This guide shows how to
write one in Teal, how to replace a window of the desktop's own, and what else
of the desktop you or an agent can change.

An app is one file, `apps/NAME.tl`, on the desktop. `open NAME` in a terminal
starts it, where NAME has letters, digits, `_` and `-`, and is none of the desktop's
own, such as `log` or `guide`. There is no HTML and no JavaScript in it: the program says which
parts its window has, and the desktop draws them. [`cosmic.ui`] is the module.

## a first app

Type `edit apps/count.tl` in a terminal of the desktop, and save this:

```teal file=apps/count.tl
local Ui = require("cosmic.ui")

local count = 0

Ui.run{
  title = "Count",
  draw = function(): Ui.Node
    return Ui.row{
      Ui.text("Pressed " .. tostring(count) .. " times"),
      Ui.button("Press", function() count = count + 1 end, { main = true }),
    }
  end,
}
```

`open count` shows it. The program runs as long as its window is open. Run by
itself, as here, it has none, and ends: "this program has a window on the desktop:
keep it as apps/NAME.tl there".

```sh
cosmic apps/count.tl # exits 1
```

```output
```

- `draw` returns the whole window. It is called at the start, and after each
  thing that happened. It is never asked what changed: the desktop compares.
- What a part does is a function, which changes the program's own variables.
- What is to last goes in a file, with [`cosmic.fs`]. The variables go when the
  window closes.

## edit it while it runs

Change the file and save. The window shows the new version in about a quarter
of a second. The desktop starts the new program beside the old one, and gives
it the window with its first view. What was typed in a field stays there; the
other variables start anew.

Where the new version does not work, the window stays as it was, and says what
is wrong. For types and syntax `cosmic check FILE` says the same. An error that
comes later, at a press, ends the app, and the window has a button to start it
again. `cosmic docs cosmic.ui` lists the parts with their types.

## the parts

- Words: [`Ui.text`], with a tone such as `"title"`, `"soft"` or `"bad"`.
- To press: [`Ui.button`], and [`Ui.check`], a box with a tick.
- To fill in: [`Ui.field`], of one line or several, [`Ui.choice`], and
  [`Ui.slider`], a knob from 0 to 1. A field with `focus = true` is the one that
  typing goes to: it has the caret as the window opens, and a letter that is
  typed while no field has it goes there.
- For a message: [`Ui.message`], a box with Send, whose text the desktop keeps.
- To lay out: [`Ui.row`], [`Ui.column`], [`Ui.card`] and [`Ui.table`].
- For what grows at its end, such as a talk or a log: [`Ui.feed`]. A reader who is
  at the end stays there.
- To edit a text: [`Ui.editor`], with colors, a caret and Undo. The app's
  `unsaved` has the window stay open at the first press that closes it.
- To show files: [`Ui.image`], a picture, [`Ui.code`], a text in color, and
  [`Ui.markdown`], a page whose links call your function.
- To show: [`Ui.meter`], a bar, and [`Ui.picture`], an SVG made with
  [`cosmic.svg`], such as a chart.
- To draw on: [`Ui.surface`], for what an SVG is too slow for, such as many
  points or what moves. The app draws on it with a [`Ui.Pen`], and hears where
  the pointer is. Its `shade` has the graphics card draw, by a shader in WGSL,
  such as a photo while its colors change. `pen.gpu` says where there is none.

A list whose rows come and go gives each a name with [`Ui.keyed`], so that a
caret or a tick stays with its row.

Every text is shown as text. No app can put markup, a style or a script in the
page, so a file or a web answer from anywhere is safe to show.

## files, time and the network

This app shows the last lines of `notes.md`, whoever writes that file, and
opens it in the editor:

```teal file=apps/notes.tl
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Ui = require("cosmic.ui")

local NOTES <const> = "notes.md"

--- The last ten lines of the notes.
local function last(): string
  local lines: mut {string} = {}
  local notes, _ = Fs.read(NOTES)
  for line in String.lines(notes or "No notes yet.") do
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n", math.max(1, #lines - 9))
end

local text = last()

Ui.run{
  title = "Notes",
  changed = function(path: string)
    if path == NOTES then text = last() end
  end,
  draw = function(): Ui.Node
    return Ui.column{
      Ui.text(text),
      Ui.button("Edit", function() Ui.edit(NOTES) end),
    }
  end,
}
```

```sh
cosmic apps/notes.tl # exits 1
```

```output
```

- `changed` is called with the path of each file that something else changed.
- `follows` names a file that goes on, `/dev/windows/ID/session`, and `line`
  is called with each line of it: the talk with an agent, one message a line.
  [`cosmic.agent.show`] turns each into Markdown for [`Ui.markdown`].
- `settings` returns what can be set of the app, each a [`Ui.Setting`] with its name, its value and what it may be. The person and any
  program set it by `echo size 20 > /dev/windows/ID/settings`, and the desktop keeps it with the window.
- `tick` is called each `every` seconds while the desktop is seen, for a clock or a site that is read
  again.
- `key` is called with each key that is pressed while the window is in front and
  no field, box, list or slider has the focus, for a game or a shortcut. Where a
  field has `focus = true`, letters go there instead.
- [`Ui.open`] opens a file, a window or a site, and [`Ui.edit`] the editor. Both
  work only after a press of the person's. A site asks the person as any host does.
  Your app may open all that the desktop's own do: `cosmic tailscale up`, `exit:` to
  leave an exit node, `run:` to run the file that its window has, `key:openrouter` to
  type a key, and `undo:FILE` for what an agent changed. The rules of `open.tl` hold
  for it too.
- [`cosmic.http`] reaches the network. The person is asked once for each host,
  and the yes is kept for all apps and agents.
  A public site answers only where it lets pages of a browser read it.

- [`Ui.desk`] makes the calls that an agent has, all but `ask` and `picture`: `Ui.desk("shell", { line = "ls" })`
  runs a line in a terminal, and
  `Ui.desk("agent", { say = "…" })` starts an agent. The last costs money, so it
  works once after each press of a button, of Enter in a field, of Send in a message,
  or of Ctrl-S in an editor.
- `/dev/windows` has the windows as files, which an app reads
  with [`Fs.read`] and writes with [`Fs.write_output`]: `ctl` of each tells of it and moves or closes it, `body` is what it
  holds, and `settings` what may be set.

## replace a window of the desktop's own

The window that `open files` shows is such an app as well. A file
`apps/files.tl` takes its place:

1. Type `edit apps/files.tl`. The editor begins with the program that the
   desktop has.
2. Change it, and save. The window shows your version.
   Your `files` and `search` run before you open them, so that they show at once.
3. Remove the file, and the desktop's own is back. The address with `?plain`
   after it shows the desktop's own too, so a bad version locks nobody out.

These windows are apps of this kind: `files`, `search`, `machines`, `log`,
`view` and `edit`, which get the path of a file as their argument, and `chat`,
which gets the id of its window.

## write your own chat

The window of `open chat` is an app like the others. The desktop runs the agent
and gives its talk as a file. The app shows it, and the box that you write in. This is a whole one:

```teal file=apps/chat.tl
local Json = require("cosmic.json")
local Show = require("cosmic.agent.show")
local Ui = require("cosmic.ui")

local id = ... or ""
local wrong, page = "", ""
local said: mut {string} = {}
local talk = Show.records()
local write = Show.transcript(function(text: string) page = page .. text end, { typed = true })

--- Takes one line of the talk.
local function line(text: string)
  local event = Json.decode_object(text)!
  if event["type"] == "anew" then
    said, talk = {}, Show.records()
  elseif event["type"] == "message" then
    for _, record in ipairs(talk.event(event)) do
      page = ""
      write(record)
      table.insert(said, page)
    end
  elseif event["type"] == "note" then
    table.insert(said, Json.string_of(event["text"]) or "")
  end
end

local function send(text: string)
  local _, why = Ui.desk("tell", { window = id, say = text })
  wrong = if why ~= nil then why.message else "" end
end

Ui.run{
  title = "Chat",
  follows = "/dev/windows/" .. id .. "/session",
  line = line,
  draw = function(): Ui.Node
    local parts: mut {Ui.Node} = {}
    for i, text in ipairs(said) do
      parts[i] = Ui.keyed(tostring(i), Ui.markdown(text))
    end
    return Ui.column{
      Ui.feed(parts),
      Ui.column{ Ui.text(wrong, "bad"), Ui.message(send) },
    }
  end,
}
```

```sh
cosmic apps/chat.tl # exits 1
```

```output
```

- What follows a [`Ui.feed`] in the same column stays in sight below it.
- [`Ui.message`] is the box of a message, with Send and a microphone. The desktop
  keeps its text, so a new version of the app loses none of it.
- The app may say anything else to the agent too, once for each press. Auto mode,
  which decides for you whether the agent may reach a new host, takes for your
  word only what you wrote there, or in that box.
- An app without that box needs none: at the foot of a chat the desktop then has
  Write, and Comment on what is lit or selected, as in its own.
- The desktop's own, which `edit apps/chat.tl` begins with, shows more: a question
  of the agent's with its buttons, the notes that wait, Undo, and what it does
  now. A `line` hears of all that.

## test one

[`Ui.window`] and [`Ui.hear`] run an app with no desktop, a line at a time, so
a test needs no browser. `cosmic docs Ui.hear` has an example.

## see what is slow

The desktop measures each app, with nothing in the app for that. In a terminal:

    desk measure sql="SELECT kind, count, failed, mean, most FROM summary WHERE name = 'apps/notes.tl'"

- `app` is the time until its first view.
- `view` is the time from a press, a key or a tick until the app answers with a
  view: its `draw` and its handlers.
- `draw` is the time that the page then takes to show that view. Many parts make
  it long.
- `program` is a whole run. One that has `failed` ended with an error.

All times are in ms. The table `event` has when each view of 50 ms or more came.
The numbers stay in this browser.

To time a part of the app by itself, give it a name with [`Measure.span`]. It is
then the kind `span`, as `apps/notes.tl parse`. The kind `sql` has the time that
the app spent in SQLite.

## run a program from the start

`desktop.tl`, beside `apps`, is a program with no window. It starts with the
desktop, and again when you save it, and may run for as long as the desktop is
open. What it prints, and why it ended, is in the Log. One that does not check
does not take the place of the one that runs. There is no list of rules
for windows and no table of keys: what you want to happen is Teal.

- `/dev/events` gives a line of JSON for each thing that happens. Its
  `what` is `opened`, `closed`, `front`, `placed`, `resized`, `key`, `ended`, `file`,
  `agent` or `selection`.
- `/dev/keys` takes the keys that the program asks for, a name on each line:
  `ctrl+alt+left`, `alt+h`, `f5`. `alt` is Option, and `meta` is Cmd. They are the
  program's until it closes the file, and each press is an event `key`. A letter
  needs `ctrl`, `alt` or `meta`. Option with a letter types a sign on a Mac, such
  as `@` on a German keyboard, and no longer does once a program has that key; the
  letter is then named by its place on a US keyboard. Some keys the browser keeps,
  such as Cmd-T, and a site or a drawn page that you typed in last has them all.
- `/dev/windows/ID/ctl` tells where a window is, and takes `place` and `front`.
- `/dev/bar` takes a text for the desktop's own bar, along its upper edge: see
  "write in the bars" below.
- `/dev/clipboard` is the clipboard of the person's computer. A text that is
  written there is copied when the file is closed. A read gives
  what they copied last.

This one shares the desktop between the windows, side by side. The arrows left
and right, with Ctrl and Option, go to the window at that side:

```teal file=desktop.tl
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")

--- The open windows, from the left, and the number of the one in use.
local function windows(): ({string}, integer)
  local at: mut {string: number} = {}
  local ids: mut {string} = {}
  local front = ""
  for _, id in ipairs(Fs.list("/dev/windows")!) do
    -- One that closes meanwhile has no file any more.
    local text = Fs.read("/dev/windows/" .. id .. "/ctl")
    if text ~= nil then
      local row = Json.decode_object(text)!
      if row["open"] == true then
        at[id] = tonumber(row["x"]) or 0
        table.insert(ids, id)
        if row["front"] == true then front = id end
      end
    end
  end
  table.sort(ids, function(a: string, b: string): boolean
    if at[a] == at[b] then return a < b end
    return (at[a] or 0) < (at[b] or 0)
  end)
  for i, id in ipairs(ids) do
    if id == front then return ids, i end
  end
  return ids, 1
end

local function tell(id: string, line: string)
  local _, _ = Fs.write_output("/dev/windows/" .. id .. "/ctl", line)
end

local function tile()
  local ids, _ = windows()
  local wide = 100 / #ids
  for i, id in ipairs(ids) do
    tell(id, string.format("place %.2f%% 0 %.2f%% 100%%", (i - 1) * wide, wide))
  end
end

local keys <close> = Fs.open_write("/dev/keys")!
assert(keys:write("ctrl+alt+left\nctrl+alt+right\n"))
local events <close> = Fs.open_read("/dev/events")!
tile()
while true do
  local lines = events:read(100000)!
  if lines == false then break end
  for line in lines:gmatch("[^\n]+") do
    local event = Json.decode_object(line)!
    local what = event["what"]
    if what == "key" then
      local ids, at = windows()
      local beside = ids[if event["key"] == "ctrl+alt+left" then at - 1 else at + 1 end]
      if beside ~= nil then tell(beside, "front") end
    elseif what == "opened" or what == "closed" or what == "resized" then
      tile()
    end
  end
end
```

Away from a desktop there are no such files, so it ends at once:

```sh
cosmic desktop.tl # exits 1
```

```output
```

To do something by the clock as well, run it as a task beside the loop. While one
task waits, the other goes on. This one writes the time to a file each minute:

```teal
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Time = require("cosmic.time")

Poll.run(function()
  Poll.spawn(function()
    while true do
      local now = Time.civil(Clock.now_ns(), Time.local_zone()!)
      Fs.write("now.txt", string.format("%02d:%02d\n", now.hour, now.minute))!
      Clock.sleep(Clock.minutes(1))!
    end
  end)
  local events <close> = Fs.open_read("/dev/events")!
  while true do
    local lines = events:read(100000)!
    if lines == false then break end
    -- What happened is in `lines`, as in the program above.
  end
end)
```

`by` in an event `placed` says who moved the window: the `person`, a `program`,
or the `layout` of the desktop itself. Leave out the setting `layout columns`
where a program does this. An address that ends in `?plain` opens the desktop
without your `desktop.tl`, your style and your apps, to mend one that is in the way.
Where the desktop did not come up twice, the next start leaves `desktop.tl` out by itself.

## write in the bars

A program puts a line of text in the desktop's own bar with `/dev/bar`, and in
the bar of a window, beside its title, with `/dev/windows/ID/bar`. The last line
that was written stands there, and an empty one takes it out. `cat` of the same
file gives what is there. The desktop's bar is there only while it holds a text.

This clock is a whole `desktop.tl`. It writes the time once a minute:

```teal file=clock.tl
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Time = require("cosmic.time")

local DAYS <const> = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
local MINUTE <const> = 60 * 1000000000

while true do
  local now = Clock.now_ns()
  local at = Time.civil(now, Time.local_zone()!)
  Fs.write_output("/dev/bar", string.format("%s %02d:%02d\n", DAYS[at.weekday] or "", at.hour, at.minute))!
  Clock.sleep(MINUTE - now % MINUTE)!
end
```

An app does the same for its own window, whose id is `WINDOWID` in its
environment, as in that of a terminal. This one tells how long the tea still
needs:

```teal file=apps/tea.tl
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Ui = require("cosmic.ui")

local BAR <const> = "/dev/windows/" .. (Env.get("WINDOWID") or "") .. "/bar"
local left: integer = 5

local function tell()
  Fs.write_output(BAR, if left > 0 then string.format("%d min\n", left) else "ready\n" end)!
end

tell()
Ui.run({
  title = "Tea",
  every = 60,
  tick = function()
    left = math.max(0, left - 1)
    tell()
  end,
  draw = function(): Ui.Node
    return Ui.button("Again", function()
      left = 5
      tell()
    end)
  end,
})
```

`cosmic check` looks at both before they run:

```sh
cosmic check clock.tl apps/tea.tl
```

Each window has one text of its own in the desktop's bar, so two apps do not
write over each other. It goes when the window closes or the page is loaded
again, and that of `desktop.tl` when the program ends. In a terminal, `cosmic test && echo passed > /dev/bar`
leaves a word there.

## for an agent, and for scripts

An agent on the desktop writes `apps/NAME.tl` and opens it, like you. Where there
is no folder `apps` yet, a program makes it first with [`Fs.mkdirs`]. It also
has calls for the desktop itself, and a line `desk CALL NAME=VALUE` in a
terminal makes the same ones, all but `ask`: `desk open what=files`
or `desk app name=files`.

- The windows themselves are files, for an agent too: `cat /dev/windows/*/ctl`
  lists them with their places and problems, `echo close > /dev/windows/k7f2/ctl`
  closes one, and `cat /dev/events` tells what happens.
- `open` opens a window, `app` gives the source of an app, and `shell` runs a
  line in a terminal.
- `draw` shows a page of HTML that an agent wrote, such as a chart. It runs no
  scripts and loads nothing, so what it shows is in it. What moves is an app,
  with a [`Ui.surface`]. `picture` shows the agent what the person sees.
- `style` changes the look: `desktop.css` is a file of yours, over the
  desktop's own style.
- `agent`, `tell` and `agents` start and reach other
  agents, `ask` puts a question to the person, and `machines` lists those of the
  tailnet.

[`cosmic.agent.show`]: ../../cosmic/agent/show.tl
[`cosmic.fs`]: ../../cosmic/fs.tl
[`cosmic.http`]: ../../cosmic/http/init.tl
[`cosmic.svg`]: ../../cosmic/svg.tl
[`cosmic.ui`]: ../../cosmic/ui.tl
[`Fs.mkdirs`]: ../../cosmic/fs.tl
[`Fs.read`]: ../../cosmic/fs.tl
[`Fs.write_output`]: ../../cosmic/fs.tl
[`Measure.span`]: ../../cosmic/measure.tl
[`Ui.button`]: ../../cosmic/ui.tl
[`Ui.card`]: ../../cosmic/ui.tl
[`Ui.check`]: ../../cosmic/ui.tl
[`Ui.choice`]: ../../cosmic/ui.tl
[`Ui.code`]: ../../cosmic/ui.tl
[`Ui.column`]: ../../cosmic/ui.tl
[`Ui.desk`]: ../../cosmic/ui.tl
[`Ui.edit`]: ../../cosmic/ui.tl
[`Ui.editor`]: ../../cosmic/ui.tl
[`Ui.feed`]: ../../cosmic/ui.tl
[`Ui.field`]: ../../cosmic/ui.tl
[`Ui.hear`]: ../../cosmic/ui.tl
[`Ui.image`]: ../../cosmic/ui.tl
[`Ui.keyed`]: ../../cosmic/ui.tl
[`Ui.markdown`]: ../../cosmic/ui.tl
[`Ui.message`]: ../../cosmic/ui.tl
[`Ui.meter`]: ../../cosmic/ui.tl
[`Ui.open`]: ../../cosmic/ui.tl
[`Ui.Pen`]: ../../cosmic/ui.tl
[`Ui.picture`]: ../../cosmic/ui.tl
[`Ui.row`]: ../../cosmic/ui.tl
[`Ui.Setting`]: ../../cosmic/ui.tl
[`Ui.slider`]: ../../cosmic/ui.tl
[`Ui.surface`]: ../../cosmic/ui.tl
[`Ui.table`]: ../../cosmic/ui.tl
[`Ui.text`]: ../../cosmic/ui.tl
[`Ui.window`]: ../../cosmic/ui.tl
