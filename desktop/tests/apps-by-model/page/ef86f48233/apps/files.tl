--- The files of the desktop. This window is the desktop's own; as apps/files.tl among your files it is yours, and yours is
--- what `open files` shows: type `edit apps/files.tl`, change it, and save. Remove that file, and this one is back.
local Fs = require("cosmic.fs")
local Mime = require("cosmic.mime")
local Ui = require("cosmic.ui")

--- The most files that it shows at a time, and how many make it worth while to look for one.
local MOST <const>, MANY <const> = 300, 12

local record File
  path: string
  size: integer
end

--- `count` with a comma for each thousand.
local function commas(count: integer): string
  local text, found = tostring(count), 1
  while found > 0 do
    text, found = text:gsub("^(%d+)(%d%d%d)", "%1,%2")
  end
  return text
end

--- The files but those whose names begin with a dot, which are no one's to look at here.
local function list(): {File}
  local files: mut {File} = {}
  local paths = Fs.walk(".", { skip = function(path: string, name: string): boolean
    return path == name and name:sub(1, 1) == "."
  end })!
  for _, path in ipairs(paths) do
    -- One may go meanwhile.
    local stat = Fs.stat(path)
    if stat ~= nil then files[#files + 1] = { path = path, size = stat.size } end
  end
  return files
end

--- What no editor takes, by the end of its name; [`Mime.of`] tells of the rest.
local NO_TEXT <const>: {string: boolean} = { db = true, bin = true, wasm = true, zip = true, gz = true, tar = true, pdf = true }

--- Whether the editor takes the file `path`, by its name.
local function is_text(path: string): boolean
  if NO_TEXT[path:match("%.(%w+)$") or ""] == true then return false end
  local kind = Mime.of(path)
  return kind:match("^[aivf]%l+/") == nil or kind:match("^application/") ~= nil or kind:match("svg") ~= nil
end

local files, wanted, stale = list(), "", false

--- The row of `file`.
local function row(file: File): {Ui.Node}
  local path = file.path
  local does: mut {Ui.Node} = {}
  if is_text(path) then does[1] = Ui.button("Edit", function() Ui.edit(path) end) end
  does[#does + 1] = Ui.button("View", function() Ui.open("./" .. path) end)
  return { Ui.column{ Ui.text(path), Ui.text(commas(file.size) .. " bytes", "soft") }, Ui.row(does) }
end

Ui.run{
  title = "Files",
  changed = function(_: string) stale = true end,
  draw = function(): Ui.Node
    if stale then files, stale = list(), false end
    if #files == 0 then
      return Ui.text("No files yet. The Guide has programs that make some, or type: echo Hello > hello.txt", "soft")
    end
    local rows: mut {{Ui.Node}} = {}
    local more = 0
    for _, file in ipairs(files) do
      if file.path:lower():find(wanted:lower(), 1, true) == nil then
        -- It is not looked for.
      elseif #rows == MOST then
        more = more + 1
      else
        rows[#rows + 1] = row(file)
      end
    end
    local parts: mut {Ui.Node} = {}
    if #files > MANY then
      parts[1] = Ui.field("", wanted, { hint = "Find a file", change = function(text: string)
        wanted = text
      end })
    end
    parts[#parts + 1] = Ui.table({}, rows)
    if #rows == 0 then parts[#parts + 1] = Ui.text("No name has that in it.", "soft") end
    if more > 0 then parts[#parts + 1] = Ui.text("and " .. commas(more) .. " more", "soft") end
    return Ui.column(parts)
  end,
}
