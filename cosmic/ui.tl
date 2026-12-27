--- A program with a window on the desktop that `cosmic desktop` serves, written in Teal alone: it says what its window
--- shows, as data, and what each part of it does. The desktop draws it, in the look of all its windows.
---
---     local Ui = require("cosmic.ui")
---     local count = 0
---     Ui.run({
---       title = "Counter",
---       draw = function(): Ui.Node
---         return Ui.row({
---           Ui.text(tostring(count)),
---           Ui.button("One more", function() count = count + 1 end),
---         })
---       end,
---     })
---
--- As the file `apps/counter.tl` of the desktop it is the app `counter`: `open counter` starts it, and a change to the file
--- starts it anew: beside the one that runs, whose window it takes with its first view, or not at all where it does not work. It runs as long as its window is open, so what it knows is in its variables, and what is to last is in
--- files.
---
--- `draw` is called at the start and after each thing that happened: a button that was pressed, a text that was typed
--- ([`Ui.App`] has the others). It returns the whole window each time, and the desktop changes what is another: a field
--- keeps its caret. So a function that a part has changes the program's own state, and nothing in the window.
---
--- The parts are those of this module. None takes markup, a style or a script, so a text from anywhere is shown as text.
--- A picture is an SVG ([`Ui.picture`]), in which the desktop runs nothing.
---
--- What goes between the two is a line of JSON each way, on the program's input and output: [`Ui.Window`] has them.

local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Settings = require("cosmic.settings")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Svg = require("cosmic.svg")

--- How words on a surface stand to their place: they begin there, have their middle there, or end there.
local enum Align
  "left"
  "center"
  "right"
end

--- What draws on a surface, at places counted from its top left corner. A color is as CSS writes one, `"#ff8800"`, or a name
--- of the desktop's, which goes with its look: "paper", "bar", "line", "ink", "text", "soft", "faint", "blue", "link", "bad"
--- or "star". A mark with a number that is none, or a color that is none, is left out. What is drawn stays until the next `clear`, or until the size of the surface is another.
local class Pen
  --- How wide the surface is now, in pixels.
  width: number
  --- How high it is.
  height: number
  --- Whether [`Pen:shade`] draws here: false where the browser has no WebGPU or the computer no graphics card for it. It may turn
  --- false later.
  gpu: boolean
  --- The bytes that the graphics card has of the last `shade`, or "". It is the desktop's own: leave it as it is.
  mut held: string
  --- What was drawn, as the desktop takes it.
  marks: mut {{Json.Value}}

  --- Draws `mark`, unless one of `numbers` is none, or without end, and says whether it did.
  function mark(self, mark: {Json.Value}, numbers: {number}): boolean
    for _, value in ipairs(numbers) do
      if not (value - value == 0) then return false end
    end
    self.marks[#self.marks + 1] = mark
    return true
  end

  --- Fills the whole surface with `color`, or makes it clear.
  function clear(self, color?: string)
    self:mark({ "clear", String.as_utf8(color or "") }, {})
  end

  --- A filled rectangle with its top left corner at (x, y).
  function rect(self, x: number, y: number, width: number, height: number, color: string)
    self:mark({ "rect", x, y, width, height, String.as_utf8(color) }, { x, y, width, height })
  end

  --- A filled circle around (x, y).
  function circle(self, x: number, y: number, radius: number, color: string)
    self:mark({ "circle", x, y, radius, String.as_utf8(color) }, { x, y, radius })
  end

  --- A line `width` wide through `points`: x and y of the first, then of the second, and so on.
  function line(self, points: {number}, color: string, width?: number)
    local wide = width or 1
    if wide - wide == 0 then self:mark({ "line", points, String.as_utf8(color), wide }, points) end
  end

  --- The shape with corners at `points`, filled.
  function shape(self, points: {number}, color: string)
    self:mark({ "shape", points, String.as_utf8(color) }, points)
  end

  --- `words` at (x, y), which is on the line that they stand on, and `align` says where of them.
  function text(self, x: number, y: number, words: string, color: string, size?: number, align?: Align)
    self:mark({ "text", x, y, String.as_utf8(words), String.as_utf8(color), size or 14, align or "left" }, { x, y, size or 14 })
  end

  --- A picture of `width` by `height` with its top left corner at (x, y). `rgba` has four bytes for each of its pixels, row by
  --- row: red, green, blue, and 255 where it covers what is below.
  function pixels(self, x: number, y: number, width: integer, height: integer, rgba: string)
    if width < 1 or height < 1 or #rgba ~= width * height * 4 then
      error("ui: pixels takes a width and a height of 1 or more, and 4 bytes for each pixel", 2)
    end
    self:mark({ "pixels", x, y, width, height, Codec.base64(rgba) }, { x, y })
  end

  --- Fills the surface with what the graphics card makes of `shader`, text in WGSL with a function
  --- `fn color(at: vec2f) -> vec4f`: the red, green and blue, and how much it covers, from 0 to 1, of the place `at`, in pixels from
  --- the top left corner. It may read `surface.size`, `values[i]`, the numbers of `values`, and `data[i]`, a `u32` of each four bytes
  --- of `data`. It has no names of its own such as `Surface`, `surface_corner`, `surface_color` or `clamp`.
  ---
  --- What changes from one drawing to the next goes in `values`: a shader is made ready once, and an app may have 64. `data` goes to
  --- the card only where it is other than before. Where `gpu` is false nothing is drawn: draw in another way there. What is wrong in
  --- a shader is told as the errors of the app are, with its line. One that takes more than a second for a frame is not drawn again,
  --- as all windows wait for the card meanwhile.
  function shade(self, shader: string, values?: {number}, data?: string)
    if not self.gpu then return end
    local given = values or {}
    local now = data or ""
    local bytes = if now == "" then "" elseif now == self.held then "=" else Codec.base64(now) end
    if self:mark({ "shade", String.as_utf8(shader), Json.array(given), bytes }, given) then
      self.held = now
    end
  end
end

local record Ui
  --- How a text looks: "title" is large, "strong" stands out, "soft" stands back, "bad" says that something is wrong,
  --- "code" has letters of one width, "done" is struck through.
  enum Tone
    "title"
    "strong"
    "soft"
    "bad"
    "code"
    "done"
  end

  --- What a field takes that is no text of any kind: a number, or a day as `2026-12-26`.
  enum Takes
    "number"
    "date"
  end

  --- A part of a window, made by the functions of this module.
  record Node
    --- what it is, as the desktop knows it
    kind: string
    --- what tells it from the others beside it: see [`Ui.keyed`]
    mut key?: string
    --- its words, or what names it
    text?: string
    --- how its words look
    tone?: Tone
    --- what a field holds or a choice has now, or the text of a picture
    value?: string
    --- what stands in a field while it is empty
    hint?: string
    --- what a field takes, where that is no text of any kind
    takes?: Takes
    --- what a choice is of
    options?: {string}
    --- whether a box has its tick, or a button stands out
    on?: boolean
    --- whether typing goes to a field: see [`Ui.FieldOptions`]
    focus?: boolean
    --- whether a button cannot be pressed, or an editor leaves a long line whole
    off?: boolean
    --- how full a meter is, or where a slider stands, from 0 to 1
    part?: number
    --- how high it is
    height?: integer
    --- where a caret is at first, or below 0 for a text that is shown from its end
    mut at?: integer
    --- what draws a surface
    draw?: function(pen: Pen, seconds: number)
    --- whether it is drawn all the time
    moves?: boolean
    --- the parts in it
    kids?: {Node}
    --- what it does at `event`, with the value that it has then
    does?: function(event: string, value: string)
  end

  type Pen = Pen
  type Align = Align

  --- What the person's finger or mouse does on a surface.
  record Pointer
    --- from the left edge of the surface
    x: number
    --- from its top
    y: number
    --- whether it is pressed
    down: boolean
    --- how far a wheel was turned since the last one, in pixels: more than 0 is down
    wheel: number
  end

  record SurfaceOptions
    --- whether it is drawn anew each time that the screen is painted, not only after something happened
    moves?: boolean
    --- called as the pointer is pressed, moved or let go on it
    pointer?: function(at: Ui.Pointer)
  end

  record ButtonOptions
    --- whether it is the one that is pressed most: it stands out
    main?: boolean
    --- whether it cannot be pressed now
    off?: boolean
  end

  record FieldOptions
    --- what stands in it while it is empty
    hint?: string
    --- whether it takes several lines
    long?: boolean
    --- what it takes, for the keyboard of a phone and a picker of days. The text may be empty still
    takes?: Takes
    --- called with the text at each change
    change?: function(text: string)
    --- called with the text as Enter is pressed; a `long` one has a new line instead
    enter?: function(text: string)
    --- whether typing goes to it: it has the caret as the person opens the window, and what they type while no field of the
    --- window has it goes there, from the first letter on. A window has one such field, and [`Ui.App`]'s `key` hears no letters then
    focus?: boolean
  end

  record OpenOptions
    --- words that are then looked for in the window, which shows the first place that has them
    find?: string
  end

  --- A setting of the window, which the person and any program find beside those that each window has, in the file
  --- `/dev/windows/ID/settings`: [`cosmic.settings`]. The desktop checks a value before the app has it.
  record Setting
    --- a word
    name: string
    --- what it is now
    value: string
    --- what it may be, where that is one of some words
    choices?: {string}
    --- where it is a whole number, no less than this
    least?: integer
    --- and no more than this
    most?: integer
    --- called with what it is to be, before `draw`
    change: function(value: string)
  end

  --- What [`Ui.editor`] does.
  record EditorOptions
    --- called with the whole text soon after it changed, and before a button is pressed or it is saved
    change?: function(text: string)
    --- called as Ctrl-S or Command-S is pressed
    save?: function()
    --- called as Ctrl-Enter or Command-Enter is pressed
    run?: function()
    --- whether each line has its number
    numbers?: boolean
    --- whether a long line goes on below, as it does unless this is false
    wrap?: boolean
    --- how many bytes of the text stand before the caret at first
    caret?: integer
  end

  --- What [`Ui.run`] takes.
  record App
    --- the window's title
    title: string
    --- what the window shows now
    draw: function(): Node
    --- what can be set of it, asked for with each view
    settings?: function(): {Ui.Setting}
    --- whether something in it is not saved: the window then closes at the second press alone
    unsaved?: function(): boolean
    --- called with the path of a file of the desktop that something else changed, made or removed, before `draw`
    changed?: function(path: string)
    --- a file that goes on, whose lines `line` is called with: `/dev/windows/ID/session`, the talk with the agent in a window. The desktop
    --- reads it for the app, in every browser. The app in the window of a chat hears what else happens there as well: apps/chat.tl
    --- says what. That of another window's talk ends once it is read anew, as after a terminal went on with it
    follows?: string
    --- called with each line of `follows`, those that are there and then each as it comes, before `draw`
    line?: function(text: string)
    --- called each `every` seconds, before `draw`, while the desktop is seen
    tick?: function()
    --- how many seconds lie between two calls of `tick`: 60 without it, 1 at least
    every?: integer
    --- called with each key that is pressed while the window is in front and no field, box, list or slider has the focus, before
    --- `draw`: a letter such as "a", "A" or " ", an arrow such as "ArrowLeft", "Enter", "Escape", "Backspace", "Delete", "Home",
    --- "End", "PageUp" or "PageDown". One that is held comes again and again. The browser has all others, and what is
    --- pressed with Ctrl, Alt or Command
    key?: function(key: string)
  end

  --- What an app has to say and to hear, a line at a time, for a test of one: [`Ui.run`] does this with its input and
  --- output.
  ---
  --- A line that it hears is an object. Its `view` is the last view that the desktop drew, and the app forgets what the
  --- parts of those before it do. The rest says what happened: `"files": ["notes.md"]` for changes, `"lines": ["{…}"]` of what it `follows`, `"tick": true`, `"key": "a"`, or
  --- `"setting": "size", "value": "14"` for one of its settings, or `"node": 7, "event": "press", "value": "", "count": 12` for what
  --- the person did to the part 7 of that view. `event` is "press", "change", "enter", and "typed", "save" or "run" of an editor, and
  --- `count` numbers what they did. On a surface it is "pointer", with a value such as
  --- "10.5 20 1 0": [`Ui.Pointer`]'s x, y, whether it is down, and wheel. `{}` has it draw.
  ---
  --- What it says to each is a view: `{"view": 4, "count": 12, "title": "Notes", "every": 60, "root": {…}}`. Its `root` is a
  --- tree of parts with the fields of [`Ui.Node`], where `id` stands for what a part does. `count` is of the last that it
  --- heard, `every` is there where the app has a `tick`, `keys` where it has a `key`, `follows` as it is, and `settings` where it has some. `open` has what [`Ui.open`], [`Ui.edit`] and [`Ui.show`] were
  --- called with since the view before.
  ---
  --- `{"surface": "Chart", "question": 3, "seconds": 1.5, "width": 400, "height": 200, "gpu": true, "held": false}` asks for what a surface shows, and the answer is no view:
  --- `{"marks": [["clear", ""], …], "moves": false, "question": 3}`. One that the last view does not have is answered with `"unknown": true`.
  record Window
    --- whose window it is
    app: App
    --- the `count` of the last that it heard
    mut count: integer
    --- the number of the last view
    mut view: integer
    --- what the parts of the last views do, by the view and the part
    acts: mut {integer: {function(string, string)}}
    --- the surfaces of the last view, by name
    mut surfaces: {string: Node}
    --- the bytes that the desktop has for the shader of each surface
    mut held: {string: string}
  end

  --- The variable by which the desktop tells a program that it has a window.
  IN_WINDOW: string
end

Ui.IN_WINDOW = "COSMIC_WINDOW"

--- Where the desktop answers a program ([`Ui.desk`]).
local DESKTOP <const> = "/run/desktop.sock"

--- How long it may take, in nanoseconds: a call may wait 100 seconds for each question to the person.
local ANSWER_NS <const> = 600 * 1000000000

--- The longest line that an app hears, which holds the text of one field.
local LINE_MOST <const> = 8 << 20

--- Words, on lines of their own where they have some.
function Ui.text(text: string, tone?: Ui.Tone): Ui.Node
  return { kind = "text", text = text, tone = tone }
end

--- A button that says `label` and calls `press`.
function Ui.button(label: string, press: function(), opts?: Ui.ButtonOptions): Ui.Node
  local options: Ui.ButtonOptions = opts or {}
  return {
    kind = "button",
    text = label,
    on = options.main,
    off = options.off,
    does = function(_: string, _: string) press() end,
  }
end

--- A field that holds `value`, to be typed in, with `label` before it. What is typed stays only where `change` or `enter` has the next `draw` give it as
--- `value`: a field that is to be empty after Enter is given "" then.
function Ui.field(label: string, value: string, opts: Ui.FieldOptions): Ui.Node
  local change, enter = opts.change, opts.enter
  return {
    kind = if opts.long == true then "long" else "field" end,
    text = label,
    hint = opts.hint,
    takes = opts.takes,
    focus = opts.focus,
    value = value,
    does = function(event: string, text: string)
      if event == "change" and change ~= nil then change(text) end
      if event == "enter" and enter ~= nil then enter(text) end
    end,
  }
end

--- A box with a tick in it where `on` is true. A press calls `change` with whether there is one now.
function Ui.check(label: string, on: boolean, change: function(on: boolean), tone?: Ui.Tone): Ui.Node
  return {
    kind = "check",
    text = label,
    tone = tone,
    on = on,
    does = function(_: string, value: string) change(value == "yes") end,
  }
end

--- One of `options`, `value` now, with `label` before it. Another one calls `change` with it.
function Ui.choice(label: string, options: {string}, value: string, change: function(value: string)): Ui.Node
  return {
    kind = "choice",
    text = label,
    options = options,
    value = value,
    does = function(_: string, chosen: string) change(chosen) end,
  }
end

--- Parts side by side, on more lines where there is no room. A field or a check among them takes the room that is left.
function Ui.row(parts: {Ui.Node}): Ui.Node
  return { kind = "row", kids = parts }
end

--- Parts one below the other.
function Ui.column(parts: {Ui.Node}): Ui.Node
  return { kind = "column", kids = parts }
end

--- Parts one below the other, of which more come at the end, as in a talk or a log. The window shows its end at first, and a reader who is there
--- stays there as more come. One who went up stays where they read. Have it be the last part of the window but for one: what
--- comes after it, in the same column, stays in sight at the lower end, such as [`Ui.message`]. Give each part in it a key:
--- see [`Ui.keyed`].
function Ui.feed(parts: {Ui.Node}): Ui.Node
  return { kind = "feed", kids = parts }
end

--- Parts one below the other in a box, with a title where `title` is not "".
function Ui.card(title: string, parts: {Ui.Node}): Ui.Node
  local kids: mut {Ui.Node} = {}
  if title ~= "" then kids[1] = Ui.text(title, "strong") end
  for _, part in ipairs(parts) do
    kids[#kids + 1] = part
  end
  return { kind = "card", kids = kids }
end

--- A table with the names `heads` over its columns, or with none over them where that is empty, a part for each place of each row.
function Ui.table(heads: {string}, rows: {{Ui.Node}}): Ui.Node
  local names: mut {Ui.Node} = {}
  for i, name in ipairs(heads) do
    names[i] = { kind = "head", text = name }
  end
  local lines: mut {Ui.Node} = if #names > 0 then { { kind = "line", kids = names } } else {} end
  for _, row in ipairs(rows) do
    local cells: mut {Ui.Node} = {}
    for i, part in ipairs(row) do
      cells[i] = { kind = "cell", kids = { part } }
    end
    lines[#lines + 1] = { kind = "line", kids = cells }
  end
  return { kind = "table", kids = lines }
end

--- `part`, no less than 0 and no more than 1.
local function within(part: number): number
  return math.max(0, math.min(1, if part ~= part then 0 else part end))
end

--- A bar that is full where `part` is 1 and empty where it is 0, with `label` before it.
function Ui.meter(label: string, part: number): Ui.Node
  return { kind = "meter", text = label, part = within(part) }
end

--- A picture made with [`cosmic.svg`], such as a chart, for which `about` stands where it is not seen.
function Ui.picture(picture: Svg.Node, about: string): Ui.Node
  return { kind = "picture", text = about, value = Svg.render(picture) }
end

--- A text to be edited, in the colors of a file called `name` where cosmic reads its language. It fills what the window has left. The
--- caret, the selection and Undo are the browser's own, and `text` takes the place of what is there only where it is another than the
--- app last heard. An app has one.
function Ui.editor(name: string, text: string, opts: Ui.EditorOptions): Ui.Node
  local change, save, run = opts.change, opts.save, opts.run
  return {
    kind = "editor",
    text = name,
    value = text,
    on = opts.numbers,
    off = opts.wrap == false,
    at = opts.caret,
    does = function(event: string, value: string)
      if event == "typed" and change ~= nil then change(value) end
      if event == "save" and save ~= nil then save() end
      if event == "run" and run ~= nil then run() end
    end,
  }
end

--- The picture in the file `path` of the desktop, a PNG, JPEG, GIF, WebP or SVG, no larger than the window, for which `about` stands
--- where it is not seen.
function Ui.image(path: string, about: string): Ui.Node
  return { kind = "image", text = about, value = path }
end

--- `text` in the colors of a file called `name`, where cosmic reads its language ([`cosmic.highlight`]).
function Ui.code(text: string, name: string): Ui.Node
  return { kind = "code", text = name, value = text }
end

--- `text`, Markdown, as a page. `go` is called with where a link leads that was pressed: without it, or where it does nothing, nothing
--- opens. What it opens is by [`Ui.open`].
function Ui.markdown(text: string, go?: function(to: string)): Ui.Node
  return { kind = "markdown", value = text, does = if go ~= nil then function(_: string, to: string) go(to) end else nil end }
end

--- A knob to drag, from 0 to 1, which stands at `value`. `change` is called with where it stands then.
function Ui.slider(label: string, value: number, change: function(value: number)): Ui.Node
  return {
    kind = "slider",
    text = label,
    part = within(value),
    does = function(_: string, now: string) change(tonumber(now) or 0) end,
  }
end

--- A canvas that `draw` draws on, `height` high and as wide as its place, which the pen says. It is known by `about`, which
--- is read to a person who does not see it: no two in a window have the same. `draw` is called after each view and each change of
--- its size, and with `moves` each time that the screen is painted, with the seconds since some moment. A window has at most 8 surfaces, each at most 2048 high. The program draws on it by itself, so it stays quick where the page is busy.
function Ui.surface(about: string, height: integer, draw: function(pen: Ui.Pen, seconds: number), opts?: Ui.SurfaceOptions): Ui.Node
  local options: Ui.SurfaceOptions = opts or {}
  local pointer = options.pointer
  return {
    kind = "surface",
    text = about,
    height = height,
    draw = draw,
    moves = options.moves,
    does = if pointer ~= nil then function(_: string, value: string)
      local x, y, down, wheel = value:match("^(%S+) (%S+) (%S+) (%S+)$")
      pointer({ x = tonumber(x) or 0, y = tonumber(y) or 0, down = down == "1", wheel = tonumber(wheel) or 0 })
    end else nil end,
  }
end

--- The box of a message: a field that grows, with Send, and a microphone where the browser can write down what is said. `send` is
--- called with the text as the person presses Send or Enter; Shift-Enter makes a new line. Typing goes there while no field has the caret,
--- as with `focus` in [`Ui.FieldOptions`]. The desktop keeps its text, so the box is empty once that is sent, and nothing that is typed
--- is lost while the app is at work or starts again. A window has one at most.
function Ui.message(send: function(text: string)): Ui.Node
  return { kind = "message", does = function(_: string, text: string) send(text) end }
end

--- `node`, known by `key` among the parts beside it. Give the parts of a list keys of their own where some come and go:
--- a caret or a tick then stays with its part, and not with its place.
function Ui.keyed(key: string, node: Ui.Node): Ui.Node
  node.key = key
  return node
end

--- A part as a view has it.
local record Drawn
  kind: string
  key?: string
  text?: string
  tone?: Ui.Tone
  value?: string
  hint?: string
  takes?: string
  options?: {string}
  on?: boolean
  focus?: boolean
  off?: boolean
  part?: number
  height?: integer
  at?: integer
  kids?: {Drawn}
  id?: integer
end

--- What is to open: see [`Ui.open`].
local record Opened
  what?: string
  edit?: boolean
  window?: string
  find?: string
end

local record View
  view: integer
  count: integer
  title: string
  every?: integer
  keys?: boolean
  follows?: string
  settings?: {Settings.Setting}
  unsaved?: boolean
  open?: {Opened}
  root: Drawn
end

--- What is to open with the next view.
local opened: mut {Opened} = {}

--- Opens `what` on the desktop, as the word `open` of its shell does: a file, an app, one of its windows such as "guide", or
--- a site, http://name/path. For what a button or Enter does: the desktop opens nothing without a press of the person's.
--- It also takes what the desktop's own apps do: `cosmic tailscale up`, with `--exit-node=NAME` or not; `exit:`, which leaves the exit node; `run:`,
--- which runs the file of its window; `key:openrouter`, which has the person type a key; `undo:FILE`; and, for the chat that the app
--- follows, `judged:N` and `unnote:ID`.
function Ui.open(what: string, opts?: Ui.OpenOptions)
  opened[#opened + 1] = { what = what, find = if opts ~= nil then opts.find else nil end }
end

--- Brings the window to the front whose id is `window`, as `/dev/windows` lists them.
function Ui.show(window: string, opts?: Ui.OpenOptions)
  opened[#opened + 1] = { window = window, find = if opts ~= nil then opts.find else nil end }
end

--- Opens the file `path` in the desktop's editor, as [`Ui.open`] opens one to be read.
function Ui.edit(path: string, opts?: Ui.OpenOptions)
  opened[#opened + 1] = { what = path, edit = true, find = if opts ~= nil then opts.find else nil end }
end

--- What an app hears.
local record Heard
  files?: {string}
  lines?: {string}
  tick?: boolean
  key?: string
  view?: integer
  node?: integer
  event?: string
  value?: string
  setting?: string
  count?: integer
  surface?: string
  question?: integer
  gpu?: boolean
  held?: boolean
  seconds?: number
  width?: number
  height?: number
end

--- `text` as JSON takes it: a file or a program may have given bytes that are no text.
local function words(text?: string): string?
  return if text ~= nil then String.as_utf8(text) else nil end
end

--- `f` of each of `list`.
local function mapped<A is Some, B is Some>(list: {A}, f: function(A): B): {B}
  local out: mut {B} = {}
  for _, one in ipairs(list) do
    out[#out + 1] = f(one)
  end
  return out
end

--- `node` as a view has it. What it does goes to `acts`, and its place there stands for it. A surface goes to `surfaces`.
local function drawn(node: Ui.Node, acts: mut {function(string, string)}, surfaces: mut {string: Ui.Node}, told?: string): Drawn
  local options, does, kids = node.options, node.does, node.kids
  if does ~= nil then acts[#acts + 1] = does end
  local id = if does ~= nil then #acts else nil end
  if node.draw ~= nil then
    local name = words(node.text) or ""
    if surfaces[name] ~= nil then error("ui: two surfaces have the name \"" .. name .. "\"") end
    surfaces[name] = node
  end
  return {
    kind = node.kind,
    key = words(node.key),
    text = words(node.text),
    tone = node.tone,
    -- A long text that has just come from there does not go back.
    value = if node.kind == "editor" and node.value == told then nil else words(node.value) end,
    hint = words(node.hint),
    takes = node.takes,
    options = if options ~= nil then mapped(options, String.as_utf8) else nil end,
    on = node.on,
    focus = node.focus,
    off = node.off,
    part = node.part,
    height = node.height,
    at = node.at,
    kids = if kids ~= nil then mapped(kids, function(kid: Ui.Node): Drawn return drawn(kid, acts, surfaces, told) end) else nil end,
    id = id,
  }
end

--- The window of `app`, for a test. [`Ui.hear`] tells it what happens.
function Ui.window(app: Ui.App): Ui.Window
  return { app = app, count = 0, view = 0, acts = {}, surfaces = {}, held = {} }
end

--- Has the app of `window` do what `line` says, and returns the view that it draws then, one line of JSON. Nil and a [`Failure`]
--- where `line` is no such line. What the app itself raises goes through.
function Ui.hear(window: Ui.Window, line: string): (string) | (nil, Failure)
  local object, why = Json.decode_object(line)
  if object == nil then return nil, why end
  local heard, wrong = Shape.record_of("Heard"):into(object)
  if heard == nil then return nil, wrong end
  local surface = heard.surface
  if surface ~= nil then
    -- One that the last view does not have is drawn no more.
    local marks: mut {{Json.Value}} = {}
    local pen: Pen = { width = heard.width or 0, height = heard.height or 0, marks = marks, gpu = heard.gpu == true, held = if heard.held == true then window.held[surface] or "" else "" end }
    local node = window.surfaces[surface]
    local draw = if node ~= nil then node.draw else nil end
    if draw ~= nil then draw(pen, heard.seconds or 0) end
    local held: mut {string: string} = { [surface] = pen.held }
    for name, bytes in pairs(window.held) do
      if name ~= surface and window.surfaces[name] ~= nil then held[name] = bytes end
    end
    window.held = held
    return Json.encode({ question = heard.question or 0, marks = Json.array(marks), moves = node ~= nil and node.moves == true, unknown = node == nil })
  end
  local app = window.app
  local changed, tick, hears = app.changed, app.tick, app.line
  if changed ~= nil then
    for _, file in ipairs(heard.files or {}) do
      changed(file)
    end
  end
  if hears ~= nil then
    for _, text in ipairs(heard.lines or {}) do
      hears(text)
    end
  end
  -- The person presses what they see, so what a view does is kept until the desktop has one after it.
  local seen = heard.view or 0
  for view in pairs(window.acts) do
    if view < seen then window.acts[view] = nil end
  end
  if heard.tick == true and tick ~= nil then tick() end
  local pressed, key = heard.key, app.key
  if pressed ~= nil and key ~= nil then key(pressed) end
  window.count = heard.count or window.count
  local settings = app.settings
  if heard.setting ~= nil and settings ~= nil then
    for _, one in ipairs(settings()) do
      if one.name == heard.setting then one.change(heard.value or "") end
    end
  end
  local view, node, event = heard.view, heard.node, heard.event
  if view ~= nil and node ~= nil and event ~= nil then
    -- A part of a view from long ago is there no more.
    local acts = window.acts[view]
    local does = if acts ~= nil then acts[node] else nil end
    if does ~= nil then does(event, heard.value or "") end
  end
  local acts: mut {function(string, string)} = {}
  local surfaces: mut {string: Ui.Node} = {}
  local unsaved = app.unsaved
  local root = drawn(app.draw(), acts, surfaces, if heard.event == "typed" then heard.value else nil end)
  window.surfaces = surfaces
  window.view = window.view + 1
  window.acts[window.view] = acts
  local now: View = {
    view = window.view,
    count = window.count,
    title = String.as_utf8(app.title),
    every = if tick ~= nil then math.max(1, app.every or 60) else nil end,
    keys = if key ~= nil then true else nil end,
    follows = app.follows,
    settings = if settings ~= nil then mapped(settings(), function(one: Ui.Setting): Settings.Setting
      return { name = String.as_utf8(one.name), value = String.as_utf8(one.value), choices = one.choices, least = one.least, most = one.most }
    end) else nil end,
    unsaved = if unsaved ~= nil then unsaved() else nil end,
    open = if #opened > 0 then opened else nil end,
    root = root,
  }
  opened = {}
  return Json.encode_any(now)
end

--- Asks the desktop itself to do `what`, one of the calls that an agent has there, with `args`, and returns its answer:
--- `Ui.desk("shell", { line = "ls" })` runs a line in a terminal. The windows are files, in `/dev/windows`. `cosmic docs desktop-apps` lists
--- them. "agent" and "tell" cost money: each press of a button, of Enter in a field, of Send in a message, or of Ctrl-S in an editor, pays for one of them at most, in the 5 seconds
--- after it. Nil and a [`Failure`] where the
--- desktop refused it, or there is none.
function Ui.desk(what: string, args?: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
  local McpClient = require("cosmic.mcp.client")
  local Net = require("cosmic.net")
  local conn, unheard = Net.connect(Net.unix(DESKTOP), { timeout_ns = ANSWER_NS })
  if conn == nil then return nil, Failure.within(unheard, "ui: the desktop") end
  local desk = McpClient.stdio(conn, conn)
  local got, why = desk:call(what, args or {})
  local _, _ = desk:close()
  if got == nil then return nil, why end
  if got.isError == true then
    local said = got.content[1]
    return nil, Failure.new("ui: " .. (if said ~= nil then said.text else nil end or "the desktop refused it"))
  end
  return Json.object_of(got.structuredContent) or {}
end

--- Runs `app` until its window is closed: the last statement of its file. Raises where it is started elsewhere than on
--- the desktop, or cannot go on.
function Ui.run(app: Ui.App)
  if Env.get(Ui.IN_WINDOW) == nil then
    error("ui: this program has a window on the desktop: keep it as apps/NAME.tl there, and type `open NAME`", 2)
  end
  local window = Ui.window(app)
  for line in Stream.lines(Stream.from_fd(Fs.stdin.fd), LINE_MOST):each() do
    Fs.stdout:write(Ui.hear(window, line)! .. "\n")!
  end
end

return Ui
