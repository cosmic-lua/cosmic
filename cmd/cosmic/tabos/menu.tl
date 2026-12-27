--- What the menu of the desktop holds: a press beside the windows opens it, and a phone has it below its list of windows.

local Line = require("cmd.cosmic.tabos.line")
local Settings = require("cosmic.settings")

local record Menu
  --- A row of it: the word that it shows, and the line that a press on it does, as a press in the row of a window's title does.
  record Item
    text: string
    line: string
    --- whether it is words for the agent, whose text has a star before it.
    words: boolean
  end
end

--- The desktop's own windows that `open` takes by a word, in the order of the menu.
local WINDOWS <const> = { "terminal", "chat", "agent", "files", "search", "machines", "log", "guide", "pen" }
--- The files of the person's that take the place of a part of the desktop, which shows nothing without a file.
local PARTS <const> = { edit = true, view = true }

--- The rows, where `defaults` is the person's file of settings and `paths` are the files there are, in a page that runs `programs`. First come the commands of the desktop's own
--- setting `tag`, then the desktop's windows, then the person's apps.
function Menu.items(defaults: string, paths: {string}, programs: string): {Menu.Item}
  local items: mut {Menu.Item} = {}
  local there: mut {string: boolean} = {}
  local function add(text: string, line: string, words: boolean)
    if there[line] == true then return end
    there[line] = true
    items[#items + 1] = { text = text, line = line, words = words }
  end
  for _, one in ipairs(Settings.defaults(defaults, { "desktop" })) do
    if one.name == "tag" then
      for _, piece in ipairs(Line.pieces(Line.row(one.value), programs, "~", paths)) do
        add(if piece.words then "✦ " .. piece.line else piece.line end, piece.line, piece.words)
      end
    end
  end
  for _, name in ipairs(WINDOWS) do
    add(name, "open " .. name, false)
  end
  local names: mut {string} = {}
  for _, path in ipairs(paths) do
    local name = path:match("^apps/([%w_\128-\255-]+)%.tl$")
    if name ~= nil and PARTS[name] == nil and name:find("_test$") == nil then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    add(name, "open " .. name, false)
  end
  return items
end

return Menu
