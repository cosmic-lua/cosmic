--- How a line is typed, how a text looks, where windows stand, what a page of an agent is made of: what the page asks that changes nothing. A few read a
--- file of the desktop for it, such as the person's defaults.

local Failure = require("cosmic.failure")
local Highlight = require("cosmic.highlight")
local type Home = require("cmd.cosmic.tabos.home")
local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Layout = require("cmd.cosmic.tabos.layout")
local Markdown = require("cosmic.markdown")
local Settings = require("cosmic.settings")
local Shape = require("cosmic.shape")

local type Ask = {string: Json.Value}

--- What new windows begin with, and the model of `cosmic agent`: the lines of [`cosmic.settings`].
local DEFAULTS <const> = ".config/cosmic/settings"

--- The paths of the files of the desktop.
local function paths_of(files: Home.Files): ({string}) | (nil, Failure)
  local list, why = files:list()
  if list == nil then return nil, why end
  local paths: mut {string} = {}
  for i, f in ipairs(list) do
    paths[i] = f.path
  end
  return paths
end

--- What the page of a type and a body, its bytes in base64, says.
local function said(_files: Home.Files, ask: Ask): (Ask) | (nil, Failure)
  local kind, body = ask["type"], ask["body"]
  if not (kind is string and body is string) then
    return nil, Failure.new("said takes a type and a body")
  end
  local text, why = require("cmd.cosmic.tabos.desktop").said(kind, body)
  if text == nil then return nil, why end
  return { text = text }
end

--- Where the windows `spots` stand in columns.
local function layout(_files: Home.Files, ask: Ask): (Ask) | (nil, Failure)
  local width, height = ask["width"], ask["height"]
  if not (width is integer and height is integer) then
    return nil, Failure.new("layout takes a width and a height")
  end
  local spots: mut {Layout.Spot} = {}
  for _, row in ipairs(Json.array_of(ask["spots"]) or {}) do
    local one, wrong = Shape.record_of("cmd.cosmic.tabos.layout.Spot"):into(row)
    if one == nil then return nil, wrong end
    spots[#spots + 1] = one
  end
  local places: mut {Json.Value} = {}
  for _, at in ipairs(Layout.columns(width, height, spots)) do
    places[#places + 1] = { id = at.id, x = at.x, y = at.y, width = at.width, height = at.height, moved = at.moved }
  end
  return { places = Json.array(places) }
end

--- Where the parts of a program's text begin, how long they are, and of what kind.
local function highlight(_files: Home.Files, ask: Ask): (Ask) | (nil, Failure)
  local text, name = ask["text"], ask["name"]
  if not (text is string) or not (name is string) then
    return nil, Failure.new("highlight takes a text and a name")
  end
  local language = Highlight.language(name)
  if language == nil then return {} end
  local spans: mut {Json.Value} = {}
  for _, span in ipairs(Highlight.spans(text, language)) do
    spans[#spans + 1] = span.offset
    spans[#spans + 1] = span.length
    spans[#spans + 1] = span.kind
  end
  return { spans = Json.array(spans) }
end

--- The text of the settings `list`, or with a `text`, what that sets among them, or with `names`, what a new window of these names
--- begins with: what the person's file of defaults gives it, and before that what was `chosen` for it, a value by its name.
local function settings(files: Home.Files, ask: Ask): (Ask) | (nil, Failure)
  local list: mut {Settings.Setting} = {}
  for _, row in ipairs(Json.array_of(ask["list"]) or {}) do
    local one, wrong = Shape.record_of("cosmic.settings.Setting"):into(row)
    if one == nil then return nil, wrong end
    list[#list + 1] = one
  end
  local names: mut {string} = {}
  for _, name in ipairs(Json.array_of(ask["names"]) or {}) do
    if name is string then names[#names + 1] = name end
  end
  if #names > 0 then
    local found = files:read(DEFAULTS)
    local chosen = Json.object_of(ask["chosen"]) or {}
    local wanted: mut {Settings.Change} = {}
    local out, wrong: mut {Json.Value}, mut {Json.Value} = {}, {}
    local had: mut {string: boolean} = {}
    for name, value in pairs(chosen) do
      -- The app may have another now, or none of that name.
      if value is string and Settings.set(list, { { name = name, value = value } }) ~= nil then
        wanted[#wanted + 1] = { name = name, value = value }
        had[name] = true
      end
    end
    for _, one in ipairs(Settings.defaults(if found ~= nil then found else "" end, names)) do
      if had[one.name] == nil then
        -- Each by itself: one that is wrong takes no other with it.
        local set, why = Settings.set(list, { one })
        if set == nil then wrong[#wrong + 1] = why.message else wanted[#wanted + 1] = one end
      end
    end
    local set, why = Settings.set(list, wanted)
    if set == nil then return nil, why end
    for _, one in ipairs(set) do
      out[#out + 1] = { name = one.name, value = one.value }
    end
    return { changes = Json.array(out), wrong = Json.array(wrong) }
  end
  local text = Json.string_of(ask["text"])
  if text == nil then return { text = Settings.text(list) } end
  local changes, why = Settings.changes(list, text)
  -- The page tells the message alone, so the line goes in it.
  if changes == nil then return nil, Failure.new(tostring(why)) end
  local out: mut {Json.Value} = {}
  for i, one in ipairs(changes) do
    out[i] = { name = one.name, value = one.value }
  end
  return { changes = Json.array(out) }
end

--- The page `html` made whole, with the components that it names.
local function components(files: Home.Files, ask: Ask): (Ask) | (nil, Failure)
  local Components = require("cmd.cosmic.tabos.components")
  local list, why = files:list()
  if list == nil then return nil, why end
  local names: mut {string} = {}
  for _, f in ipairs(list) do
    local name = f.path:match("^components/(.+)$")
    if name ~= nil then names[#names + 1] = name end
  end
  local function file(name: string): string?
    local real, _ = files:real("components/" .. name)
    local body, _ = files:read(real or "")
    return body
  end
  local html = ask["html"]
  if not (html is string) then return nil, Failure.new("components takes a page") end
  local whole = Components.whole(html, names, file)
  local problems: mut {Json.Value} = {}
  for i, problem in ipairs(whole.problems) do
    problems[i] = problem
  end
  return { html = whole.html, problems = Json.array(problems) }
end

local record Texts
  --- What it answers the page, by the request's name.
  DOES: {string: function(files: Home.Files, ask: Ask): (Ask) | (nil, Failure)}
end

Texts.DOES = {
  talked = function(_files, ask): (Ask) | (nil, Failure)
    return { text = require("cmd.cosmic.tabos.desktop").talked(Json.array_of(ask["lines"]) or {}) }
  end,
  said = said,
  calls = function(_files, _ask): (Ask) | (nil, Failure)
    return { text = require("cmd.cosmic.tabos.desktop").calls() }
  end,
  line = function(_files, ask): (Ask) | (nil, Failure)
    local text, folder, at = ask["words"], ask["folder"], ask["at"]
    if not (text is string and folder is string and at is string) then
      return nil, Failure.new("line takes words, a folder and where the prompt stands")
    end
    local line = require("cmd.cosmic.tabos.line").of(text, folder, at)
    return if line ~= nil then { line = line.text, runs = line.runs } else {} end
  end,
  row = function(files, ask): (Ask) | (nil, Failure)
    local Line = require("cmd.cosmic.tabos.line")
    local paths, why = paths_of(files)
    if paths == nil then return nil, why end
    local pieces: mut {Json.Value} = {}
    local commands = Line.row(Json.string_of(ask["tag"]) or "", Json.string_of(ask["file"]), Json.string_of(ask["window"]))
    for i, one in ipairs(Line.pieces(commands, Json.string_of(ask["programs"]) or "", Json.string_of(ask["folder"]) or "~", paths)) do
      pieces[i] = { line = one.line, words = one.words }
    end
    return { pieces = Json.array(pieces) }
  end,
  menu = function(files, ask): (Ask) | (nil, Failure)
    local paths, why = paths_of(files)
    if paths == nil then return nil, why end
    local found = files:read(DEFAULTS)
    local items: mut {Json.Value} = {}
    for i, item in ipairs(require("cmd.cosmic.tabos.menu").items(if found ~= nil then found else "" end, paths, Json.string_of(ask["programs"]) or "")) do
      items[i] = { text = item.text, line = item.line, words = item.words }
    end
    return { items = Json.array(items) }
  end,
  layout = layout,
  markdown = function(_files, ask): (Ask) | (nil, Failure)
    local text = ask["text"]
    if not (text is string) then return nil, Failure.new("markdown takes a text") end
    return { html = Html.raw(Markdown.html(text)) }
  end,
  marks = function(_files, ask): (Ask) | (nil, Failure)
    return require("cmd.cosmic.tabos.marks").answer(ask)
  end,
  highlight = highlight,
  settings = settings,
  components = components,
}

return Texts
