--- Windowed programs for the desktop of use.cosmic.as, written in Teal. A program describes what its window shows as data and
--- what each part does. The desktop draws the window in the style of all its windows.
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
--- Saved as `apps/counter.tl` on the desktop, this program is the app `counter`. Run `open counter` to start it.
--- Editing the file starts a new copy beside the running one: it takes over the window on its first view, or leaves
--- the old one running if it fails. The app runs as long as its window is open, so keep working state in variables
--- and persistent data in files.
---
--- The desktop calls `draw` at startup and after each event, such as a button press or typed text ([`Ui.App`] lists
--- the others). `draw` returns the whole window each time, and the desktop updates only what changed, so a field
--- keeps its caret. An event handler changes only the program's state, not the window.
---
--- All window parts come from this module. None accepts markup, styles, or scripts, so text from any source is shown
--- as plain text. A picture is an SVG ([`Ui.picture`]) in which the desktop runs nothing.
---
--- The program and the desktop communicate with one line of JSON each way on the program's input and output. See
--- [`Ui.Window`].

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

--- How text aligns to its position on a surface: starts there, centers there, or ends there.
local enum Align
  "left"
  "center"
  "right"
end

--- Draws on a surface using coordinates from its top-left corner. A color is a CSS color such as `"#ff8800"`, or a
--- desktop theme name: "paper", "bar", "line", "ink", "text", "soft", "faint", "blue", "link", "bad" or "star". A
--- mark with a number that is not finite, or with an invalid color, draws nothing. Drawings persist until the next
--- `clear` or until the surface resizes.
local class Pen
  --- Surface width in pixels.
  width: number
  --- Surface height in pixels.
  height: number
  --- Whether [`Pen:shade`] can draw. False if the browser lacks WebGPU or the computer lacks a supported GPU; this
  --- may become false later.
  gpu: boolean
  --- The bytes held on the GPU from the last `shade`, or "". Managed by the desktop; do not modify.
  mut held: string
  --- Drawing commands recorded for the desktop.
  marks: mut {{Json.Value}}

  --- Draws `mark` if every value in `numbers` is finite, and returns whether it did.
  function mark(self, mark: {Json.Value}, numbers: {number}): boolean
    for _, value in ipairs(numbers) do
      if not (value - value == 0) then return false end
    end
    self.marks[#self.marks + 1] = mark
    return true
  end

  --- Fills the surface with `color`, or clears it to transparent.
  function clear(self, color?: string)
    self:mark({ "clear", String.as_utf8(color or "") }, {})
  end

  --- Draws a filled rectangle with its top-left corner at (x, y).
  function rect(self, x: number, y: number, width: number, height: number, color: string)
    self:mark({ "rect", x, y, width, height, String.as_utf8(color) }, { x, y, width, height })
  end

  --- Draws a filled circle centered at (x, y).
  function circle(self, x: number, y: number, radius: number, color: string)
    self:mark({ "circle", x, y, radius, String.as_utf8(color) }, { x, y, radius })
  end

  --- Draws a line of width `width` through `points`, given as alternating x and y coordinates.
  function line(self, points: {number}, color: string, width?: number)
    local wide = width or 1
    if wide - wide == 0 then self:mark({ "line", points, String.as_utf8(color), wide }, points) end
  end

  --- Draws a filled polygon with vertices at `points`.
  function shape(self, points: {number}, color: string)
    self:mark({ "shape", points, String.as_utf8(color) }, points)
  end

  --- Draws `words` at (x, y) on the text baseline, aligned according to `align`.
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

  --- Fills the surface using the WGSL `shader`, which must define `fn color(at: vec2f) -> vec4f`. The function
  --- returns red, green, blue, and alpha (0 to 1) for pixel `at`, measured from the top-left corner. It may read
  --- `surface.size`, `values[i]` (from `values`), and `data[i]` (each four bytes of `data` as a `u32`). Do not define
  --- `Surface`, `surface_corner`, `surface_color`, or `clamp`.
  ---
  --- Pass per-frame inputs in `values`: each shader is compiled once, and an app may have at most 64. `data` is
  --- uploaded to the GPU only when it changes. When `gpu` is false, nothing is drawn; draw with other methods
  --- instead. Shader errors are reported like app errors, with line numbers. A shader that takes more than a second
  --- for a frame is disabled, because all windows wait for the GPU.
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
  --- Text styles: "title" is large, "strong" is emphasized, "soft" is muted, "bad" indicates an error, "code" is
  --- monospace, and "done" is struck through.
  enum Tone
    "title"
    "strong"
    "soft"
    "bad"
    "code"
    "done"
  end

  --- Input kind for a non-text field: a number, or a date such as `2026-12-26`.
  enum Takes
    "number"
    "date"
  end

  --- A part of a window, made by the functions of this module.
  record Node
    --- node kind, as the desktop knows it
    kind: string
    --- identifies this node among its siblings; see [`Ui.keyed`]
    mut key?: string
    --- label or display text
    text?: string
    --- text style
    tone?: Tone
    --- current field value, selected option, or picture text
    value?: string
    --- placeholder shown when a field is empty
    hint?: string
    --- input kind for a non-text field
    takes?: Takes
    --- available options for a choice
    options?: {string}
    --- whether a checkbox is checked, or a button is emphasized
    on?: boolean
    --- whether typing goes to this field; see [`Ui.FieldOptions`]
    focus?: boolean
    --- whether a button is disabled, or an editor disables line wrapping
    off?: boolean
    --- meter fill level or slider position, from 0 to 1
    part?: number
    --- how high it is
    height?: integer
    --- where a caret is at first, or below 0 for a text that is shown from its end
    mut at?: integer
    --- what draws a surface
    draw?: function(pen: Pen, seconds: number)
    --- whether the surface redraws continuously
    moves?: boolean
    --- child nodes
    kids?: {Node}
    --- event handler called on `event` with the current value
    does?: function(event: string, value: string)
  end

  type Pen = Pen
  type Align = Align

  --- Pointer state (mouse or touch) on a surface.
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
    --- whether the surface redraws on every screen paint, not only after events
    moves?: boolean
    --- called when the pointer is pressed, moved, or released on the surface
    pointer?: function(at: Ui.Pointer)
  end

  record ButtonOptions
    --- whether this is the primary button, styled to stand out
    main?: boolean
    --- whether the button is disabled
    off?: boolean
  end

  record FieldOptions
    --- placeholder shown while the field is empty
    hint?: string
    --- whether the field accepts multiple lines
    long?: boolean
    --- input kind, used for mobile keyboards and date pickers; the text may still be empty
    takes?: Takes
    --- called with the text at each change
    change?: function(text: string)
    --- called with the text when Enter is pressed; a `long` field inserts a newline instead
    enter?: function(text: string)
    --- whether this field receives typing: it gets the caret when the window opens, and any text typed while no field
    --- is focused goes here from the first letter. A window can have one such field, and [`Ui.App`]'s `key` does not
    --- receive letters while it is set
    focus?: boolean
  end

  record OpenOptions
    --- text to search for in the window, jumping to the first match
    find?: string
  end

  --- A window setting, exposed alongside standard window settings in `/dev/windows/ID/settings`
  --- ([`cosmic.settings`]). The desktop validates each value before passing it to the app.
  record Setting
    --- a word
    name: string
    --- current value
    value: string
    --- allowed values, when restricted to a fixed list
    choices?: {string}
    --- minimum value, when the setting is an integer
    least?: integer
    --- maximum value, when the setting is an integer
    most?: integer
    --- called with the new value before `draw`
    change: function(value: string)
  end

  --- Options for [`Ui.editor`].
  record EditorOptions
    --- called with the full text shortly after it changes, and before any button press or save
    change?: function(text: string)
    --- called when Ctrl-S or Command-S is pressed
    save?: function()
    --- called when Ctrl-Enter or Command-Enter is pressed
    run?: function()
    --- whether to show line numbers
    numbers?: boolean
    --- whether to wrap long lines (true by default)
    wrap?: boolean
    --- initial caret offset in bytes from the start of the text
    caret?: integer
  end

  --- Options for [`Ui.run`].
  record App
    --- the window's title
    title: string
    --- returns the current window contents
    draw: function(): Node
    --- returns the window's settings, called on each view
    settings?: function(): {Ui.Setting}
    --- returns whether the window has unsaved changes; if true, closing requires a second press
    unsaved?: function(): boolean
    --- Called before `draw` with the path of a desktop file that something else created, changed or removed.
    changed?: function(path: string)
    --- A growing file whose lines are passed to `line`, such as `/dev/windows/ID/session` for an agent conversation
    --- in a window. The desktop reads it for the app in every browser. An app in a chat window also receives other
    --- events from that chat; apps/chat.tl describes them. Following another window's session stops if it is read
    --- from the start again, such as after a terminal continues it.
    follows?: string
    --- Called before `draw` with each existing line of `follows`, then with each new line as it arrives.
    line?: function(text: string)
    --- Called every `every` seconds before `draw`, while the desktop is visible.
    tick?: function()
    --- Seconds between `tick` calls. Defaults to 60; minimum is 1.
    every?: integer
    --- Called before `draw` for each key pressed while the window is in front and no field, box, list or slider has
    --- focus. Receives a character such as "a", "A" or " ", an arrow key such as "ArrowLeft", or "Enter", "Escape",
    --- "Backspace", "Delete", "Home", "End", "PageUp" or "PageDown". A held key repeats. The browser keeps all other
    --- keys and any key pressed with Ctrl, Alt or Command.
    key?: function(key: string)
  end

  --- The line-by-line JSON protocol an app speaks, exposed for tests. [`Ui.run`] runs this protocol on its input and
  --- output.
  ---
  --- Each input line is a JSON object. Its `view` is the last view the desktop drew; the app drops handlers from
  --- earlier views. The other fields describe the event: `"files": ["notes.md"]` for file changes,
  --- `"lines": ["{…}"]` for lines from `follows`, `"tick": true`, `"key": "a"`, `"setting": "size", "value": "14"`
  --- for a setting change, or `"node": 7, "event": "press", "value": "", "count": 12` for user input on node 7 of
  --- that view. `event` is "press", "change", "enter", or for an editor "typed", "save" or "run"; `count` numbers
  --- each user action. On a surface, `event` is "pointer" with a value such as "10.5 20 1 0" ([`Ui.Pointer`]'s x, y,
  --- down state and wheel). `{}` triggers a draw.
  ---
  --- For each input line, the app writes a view:
  --- `{"view": 4, "count": 12, "title": "Notes", "every": 60, "root": {…}}`. `root` is a tree of [`Ui.Node`] fields
  --- where `id` identifies a node's handler. `count` is the last input `count` received. `every` is present if the
  --- app has `tick`, `keys` if it has `key`, `follows` if set, and `settings` if the app defines any. `open` holds
  --- the calls made to [`Ui.open`], [`Ui.edit`] and [`Ui.show`] since the previous view.
  ---
  --- `{"surface": "Chart", "question": 3, "seconds": 1.5, "width": 400, "height": 200, "gpu": true, "held": false}`
  --- requests a surface's drawing and produces a surface response instead of a view:
  --- `{"marks": [["clear", ""], …], "moves": false, "question": 3}`. If the last view does not contain that
  --- surface, the response includes `"unknown": true`.
  record Window
    --- The app that owns this window.
    app: App
    --- The `count` of the last input event received.
    mut count: integer
    --- The number of the last view drawn.
    mut view: integer
    --- Event handlers for recent views, indexed by view number and node id.
    acts: mut {integer: {function(string, string)}}
    --- Surfaces in the last view, indexed by name.
    mut surfaces: {string: Node}
    --- The shader bytes the desktop holds for each surface.
    mut held: {string: string}
  end

  --- The variable the desktop sets to tell a program that it has a window.
  IN_WINDOW: string
end

Ui.IN_WINDOW = "COSMIC_WINDOW"

--- Socket path where the desktop listens for programs ([`Ui.desk`]).
local DESKTOP <const> = "/run/desktop.sock"

--- Request timeout in nanoseconds; a call may wait 100 seconds for each user prompt.
local ANSWER_NS <const> = 600 * 1000000000

--- Maximum input line length in bytes, large enough to hold one field's text.
local LINE_MOST <const> = 8 << 20

--- Returns a text node showing `text`, preserving line breaks.
function Ui.text(text: string, tone?: Ui.Tone): Ui.Node
  return { kind = "text", text = text, tone = tone }
end

--- Returns a button labeled `label` that calls `press` when pressed.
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

--- Returns a text input field showing `value` with `label` before it. Typed text stays only if `change` or `enter`
--- passes it back as `value` in the next `draw`; pass "" after Enter to clear the field.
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

--- Returns a checkbox that is checked when `on` is true. Pressing it calls `change` with the new state.
function Ui.check(label: string, on: boolean, change: function(on: boolean), tone?: Ui.Tone): Ui.Node
  return {
    kind = "check",
    text = label,
    tone = tone,
    on = on,
    does = function(_: string, value: string) change(value == "yes") end,
  }
end

--- Returns a selector for `options` with `value` selected and `label` before it. Selecting another option calls
--- `change` with the chosen value.
function Ui.choice(label: string, options: {string}, value: string, change: function(value: string)): Ui.Node
  return {
    kind = "choice",
    text = label,
    options = options,
    value = value,
    does = function(_: string, chosen: string) change(chosen) end,
  }
end

--- Returns a horizontal row of `parts` that wraps onto more lines when space runs out. A field or checkbox in the row
--- takes the remaining space.
function Ui.row(parts: {Ui.Node}): Ui.Node
  return { kind = "row", kids = parts }
end

--- Returns a vertical column of `parts`.
function Ui.column(parts: {Ui.Node}): Ui.Node
  return { kind = "column", kids = parts }
end

--- Returns a vertical list for growing content such as a chat or log. The window starts scrolled to the bottom and
--- stays at the bottom as new items arrive; if the reader scrolls up, their position stays fixed. Place it as the
--- second-to-last item in its column so the item after it, such as [`Ui.message`], stays pinned at the bottom. Give
--- each item a key with [`Ui.keyed`].
function Ui.feed(parts: {Ui.Node}): Ui.Node
  return { kind = "feed", kids = parts }
end

--- Returns a box stacking `parts` vertically, with a heading when `title` is not "".
function Ui.card(title: string, parts: {Ui.Node}): Ui.Node
  local kids: mut {Ui.Node} = {}
  if title ~= "" then kids[1] = Ui.text(title, "strong") end
  for _, part in ipairs(parts) do
    kids[#kids + 1] = part
  end
  return { kind = "card", kids = kids }
end

--- Returns a table with `heads` as column headers (omitted if empty) and one node per cell in `rows`.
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

--- Returns `part` clamped to the range 0 to 1.
local function within(part: number): number
  return math.max(0, math.min(1, if part ~= part then 0 else part end))
end

--- Returns a progress bar with `label` before it, empty at 0 and full at 1 for `part`.
function Ui.meter(label: string, part: number): Ui.Node
  return { kind = "meter", text = label, part = within(part) }
end

--- Returns an image built with [`cosmic.svg`], such as a chart, with `about` as its fallback text.
function Ui.picture(picture: Svg.Node, about: string): Ui.Node
  return { kind = "picture", text = about, value = Svg.render(picture) }
end

--- Returns a code editor filling the remaining window space, highlighted for the language of `name` when cosmic
--- recognizes it. The browser manages the caret, selection and Undo; `text` replaces the editor contents only when it
--- differs from what the app last received. An app can have at most one editor.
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

--- Returns an image from the desktop file `path` (PNG, JPEG, GIF, WebP or SVG), shown no larger than the window, with
--- `about` as its fallback text.
function Ui.image(path: string, about: string): Ui.Node
  return { kind = "image", text = about, value = path }
end

--- Returns `text` syntax-highlighted for the language of `name` when cosmic recognizes it ([`cosmic.highlight`]).
function Ui.code(text: string, name: string): Ui.Node
  return { kind = "code", text = name, value = text }
end

--- Returns `text` rendered as Markdown. Pressing a link calls `go` with its target; if `go` is omitted or does
--- nothing, nothing opens. Use [`Ui.open`] inside `go` to open a target.
function Ui.markdown(text: string, go?: function(to: string)): Ui.Node
  return { kind = "markdown", value = text, does = if go ~= nil then function(_: string, to: string) go(to) end else nil end }
end

--- Returns a slider from 0 to 1 set to `value`. Dragging it calls `change` with the new value.
function Ui.slider(label: string, value: number, change: function(value: number)): Ui.Node
  return {
    kind = "slider",
    text = label,
    part = within(value),
    does = function(_: string, now: string) change(tonumber(now) or 0) end,
  }
end

--- Returns a canvas `height` tall that fills its container's width (reported by `pen`). `about` identifies the
--- surface and serves as its accessible label; no two surfaces in a window may share the same `about`. `draw` runs
--- after each view, on each resize, and on every frame when `moves` is set, receiving elapsed seconds from an
--- arbitrary origin. A window can have at most 8 surfaces, each at most 2048 high. Drawing does not go through the
--- page, so it stays quick while the page is busy.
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

--- Returns a growing message input with a Send button and a microphone button when the browser supports
--- speech-to-text. Pressing Send or Enter calls `send` with the text; Shift-Enter inserts a newline. Typing goes to
--- this box when no other field has focus, as with `focus` in [`Ui.FieldOptions`]. The desktop owns the draft text,
--- so the box clears on send and keeps typed text while the app is busy or restarts. A window can have at most one
--- message box.
function Ui.message(send: function(text: string)): Ui.Node
  return { kind = "message", does = function(_: string, text: string) send(text) end }
end

--- Sets `key` on `node` to identify it among its siblings and returns `node`. Give items in a changing list unique
--- keys so focus and checkboxes stay with their item instead of its position.
function Ui.keyed(key: string, node: Ui.Node): Ui.Node
  node.key = key
  return node
end

--- A node serialized for a view.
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

--- An open request queued for the next view. See [`Ui.open`].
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

--- Open requests queued for the next view.
local opened: mut {Opened} = {}

--- Opens `what` on the desktop, like the desktop shell's `open` command: a file, an app, a built-in window such as
--- "guide", or a URL such as http://name/path. Call this from a button or Enter handler; the desktop ignores open
--- requests without user action. Also accepts desktop app commands: `cosmic tailscale up` (with or without
--- `--exit-node=NAME`), `exit:` to leave the exit node, `run:` to run the window's file, `key:openrouter` to prompt
--- for a key, `undo:FILE`, and for the followed chat, `judged:N` and `unnote:ID`.
function Ui.open(what: string, opts?: Ui.OpenOptions)
  opened[#opened + 1] = { what = what, find = if opts ~= nil then opts.find else nil end }
end

--- Brings the window with id `window` (as listed in `/dev/windows`) to the front.
function Ui.show(window: string, opts?: Ui.OpenOptions)
  opened[#opened + 1] = { window = window, find = if opts ~= nil then opts.find else nil end }
end

--- Opens `path` in the desktop editor, where [`Ui.open`] opens a file for reading.
function Ui.edit(path: string, opts?: Ui.OpenOptions)
  opened[#opened + 1] = { what = path, edit = true, find = if opts ~= nil then opts.find else nil end }
end

--- An input event received by an app.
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

--- Returns a new list containing `f` applied to each element of `list`.
local function mapped<A is Some, B is Some>(list: {A}, f: function(A): B): {B}
  local out: mut {B} = {}
  for _, one in ipairs(list) do
    out[#out + 1] = f(one)
  end
  return out
end

--- Serializes `node` for a view, appending its handler to `acts` under its index and recording any surface in
--- `surfaces`.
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
    -- Avoid sending the editor text back when it matches what was just received.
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

--- Returns a test window for `app`. Drive it with [`Ui.hear`].
function Ui.window(app: Ui.App): Ui.Window
  return { app = app, count = 0, view = 0, acts = {}, surfaces = {}, held = {} }
end

--- Delivers input `line` to `window`'s app and returns the resulting view as one line of JSON. Returns nil and a
--- [`Failure`] if `line` is invalid. Errors raised by the app propagate.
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
