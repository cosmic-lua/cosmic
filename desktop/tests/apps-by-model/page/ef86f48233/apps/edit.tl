--- What edits a file: `edit NAME` opens it with the path of the file. It is the desktop's own; as apps/edit.tl among your files it is
--- yours, and yours edits each file that you open so: type `edit apps/edit.tl`, change it, and save. Remove that file, and this one is
--- back.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Ui = require("cosmic.ui")

--- The most bytes that a window takes: it hears the text as it changes.
local MOST <const> = 2 << 20

local path = ... or ""

--- Where a program finds it: what lies in `.root/` on the desktop is in its home.
local file = path:gsub("^%.root/", "/root/")

--- What the file holds now. Where there is none, an app of the desktop's own is there to begin with. Nil and why where there is one
--- that cannot be read.
local function read(): (string) | (nil, string)
  local bytes, why = Fs.read(file)
  if bytes ~= nil then
    if #bytes > MOST then return nil, "This file is too large to be edited here." end
    return bytes
  end
  if Fs.stat(file) ~= nil then return nil, why.message end
  local name = path:match("^apps/([%w_-]+)%.tl$")
  local own = if name ~= nil then Ui.desk("app", { name = name }) else nil end
  return if own ~= nil then Json.string_of(own["text"]) or "" else "" end
end

--- The text here, the one that is kept in the file, why the last try to keep it failed, and whether it was kept here.
local first, unread = read()
local text = first or ""
local kept, trouble, saved = text, "", false

--- Whether the file was removed since: its text is here alone.
local gone = false

--- Keeps the text in the file.
local function save()
  local done, why = Ui.desk("keep", { path = path, text = text })
  if done == nil then
    trouble = why.message
    return
  end
  kept, trouble, saved, gone = text, "", true, false
end

local function change(now: string)
  text, saved = now, false
end

--- Saves it, and has a terminal run it, so that its words have a place to go to.
local function run()
  save()
  if text == kept then Ui.open("run:") end
end

local runs = path:find("%.tl$") ~= nil

--- What can be set of this window: whether each line has its number, and whether a long line goes on below.
local numbers, wrap = runs, true

local function setting(name: string, on: boolean, sets: function(on: boolean)): Ui.Setting
  return { name = name, value = if on then "on" else "off" end, choices = { "on", "off" }, change = function(value: string)
    sets(value == "on")
  end }
end

--- Where the caret is at first: where a line of a table lacks its first word.
local caret = if path:find("%.csv$") ~= nil then text:find("\n,", 1, true) or 0 else 0 end

Ui.run{
  title = path,
  settings = function(): {Ui.Setting}
    return {
      setting("wrap", wrap, function(on: boolean) wrap = on end),
      setting("numbers", numbers, function(on: boolean) numbers = on end),
    }
  end,
  unsaved = function(): boolean return gone or text ~= kept end,
  -- What another window or a program writes shows here, unless it would drop a change.
  -- One that is removed stays here as it was, and can be saved again.
  changed = function(name: string)
    if name ~= path or text ~= kept then return end
    if Fs.stat(file) == nil then
      gone, saved = true, false
      return
    end
    gone = false
    local now, why = read()
    if now == kept and unread == nil then return end
    text, kept, saved, unread = now or "", now or "", false, why
  end,
  draw = function(): Ui.Node
    if path == "" then
      return Ui.text("This edits a file: type `edit NAME` in a terminal.", "soft")
    end
    local why = unread
    if why ~= nil then return Ui.text(why, "bad") end
    local tools: mut {Ui.Node} = { Ui.button(if saved then "Saved" else "Save" end, save) }
    if runs then tools[#tools + 1] = Ui.button("Run", run) end
    if trouble ~= "" then tools[#tools + 1] = Ui.text(trouble, "bad") end
    return Ui.column{
      Ui.row(tools),
      Ui.editor(path, text, { change = change, save = save, run = if runs then run else nil end, numbers = numbers, wrap = wrap, caret = caret }),
    }
  end,
}
