--- Searches all windows and files of the desktop. This window is the desktop's own; as apps/search.tl among your files it is
--- yours, and yours is what `open search` shows: type `edit apps/search.tl`, change it, and save. Remove that file, and this
--- one is back.
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local McpClient = require("cosmic.mcp.client")
local Net = require("cosmic.net")
local Regex = require("cosmic.regex")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")
local Ui = require("cosmic.ui")

--- The least that is looked for, the most results, the lines shown of each, the bytes shown of a line and the most read of a file.
local LEAST <const>, MOST <const>, LINES <const>, WIDE <const>, READ_MOST <const> = 2, 60, 3, 120, 2 << 20
--- The most bytes that are looked for, as a pattern has its limit.
local WORDS_MOST <const> = 400
--- How long what the windows held is good for, while the person types.
local FRESH <const> = Clock.seconds(1)

local record Kept
  --- its size and time, which tell whether it is another now
  stamp: string
  --- nil where the file is no text, or too long
  text?: string
end

local record Window
  window: integer
  kind: string
  title: string
end

local record Desktop
  windows: {Window}
end

local record Page
  text: string
  next?: integer
end

--- The text of the file at `path`, or nil where it has none to look in.
local kept: mut {string: Kept} = {}
local function text_of(path: string): string?
  local stat = Fs.stat(path)
  if stat == nil then return nil end
  local stamp = tostring(stat.size) .. " " .. tostring(stat.mtime_ns)
  local had = kept[path]
  if had ~= nil and had.stamp == stamp then return had.text end
  local text = if stat.size <= READ_MOST then (Fs.read(path)) else nil end
  if text ~= nil and text:sub(1, 4096):find("\0", 1, true) ~= nil then text = nil end
  kept[path] = { stamp = stamp, text = text }
  return text
end

--- What the desktop answers to `what`: its own server is there for each app, on a socket.
local session: McpClient.Session? = nil
local function asks(what: string, args: {string: Json.Value}): (Json.Value) | (nil, Failure)
  local to = session
  if to == nil then
    local conn, why = Net.connect(Net.unix("/run/desktop.sock"), { timeout_ns = Clock.seconds(5) })
    if conn == nil then return nil, why end
    to = McpClient.stdio(conn, conn)
    session = to
  end
  local got, why = to:call(what, args)
  if got == nil then
    session = nil
    return nil, why
  end
  local value = got.structuredContent
  if got.isError == true or value == nil then
    return nil, Failure.new("the desktop did not answer")
  end
  return value
end

--- A window, and what it held when it was last read.
local record Held
  window: integer
  title: string
  text: string
end

local windows: mut {Held} = {}
local read_at: integer? = nil

--- Reads all windows but those of this kind.
local function read_windows(): (boolean) | (nil, Failure)
  local now = Clock.monotonic_ns()
  if read_at ~= nil and now - read_at! < FRESH then return true end
  local got, why = asks("look", {})
  if got == nil then return nil, why end
  local desktop, unread = Shape.record_of("Desktop"):into(got)
  if desktop == nil then return nil, unread end
  local all: mut {Held} = {}
  for _, one in ipairs(desktop.windows) do
    if one.kind ~= "search" then
      local parts: mut {string} = {}
      local from: integer? = 1
      while from ~= nil do
        -- One may close meanwhile.
        local answer = asks("read", { window = one.window, from = from })
        local page = if answer ~= nil then (Shape.record_of("Page"):into(answer)) else nil end
        if page == nil then break end
        parts[#parts + 1] = page.text
        from = page.next
      end
      all[#all + 1] = { window = one.window, title = one.title, text = table.concat(parts) }
    end
  end
  windows, read_at = all, now
  return true
end

--- What finds `words`: letters large or small, of any script, and any space for a space, as the bar for one window does.
local function finder(words: string): Regex.Pattern
  local parts: mut {string} = {}
  for word in words:gmatch("%S+") do
    parts[#parts + 1] = Regex.escape(word)
  end
  return Regex.compile(table.concat(parts, "\\s+"), "iu")!
end

--- The lines of `text` in which something begins that `pattern` finds, at most LINES of them, and how many there are.
local function lines_with(text: string, pattern: Regex.Pattern): {string}, integer
  local lines: mut {string} = {}
  local count, stop = 0, 0
  for at in pattern:spans(text) do
    if at > stop then
      count = count + 1
      stop = text:find("\n", at, true) or (#text + 1)
      if #lines < LINES then
        -- A line is shown from its start, and a long one from a little before the match.
        local start = at
        while start > 1 and at - start < WIDE and text:byte(start - 1) ~= 10 do
          start = start - 1
        end
        if stop - start > WIDE then start = math.max(start, at - (WIDE // 3)) end
        lines[#lines + 1] = String.trim(String.as_utf8(String.cut(text:sub(start, stop - 1), WIDE)))
      end
    end
  end
  return lines, count
end

local wanted, stale = "", false
local paths: {string}? = nil

--- The files but those whose names begin with a dot, which are no one's to look at here.
local function all_paths(): {string}
  local had = paths
  if had ~= nil and not stale then return had end
  local now = Fs.walk(".", { skip = function(path: string, name: string): boolean
    return path == name and name:sub(1, 1) == "."
  end })!
  paths, stale = now, false
  return now
end

--- A result: its name, the lines of it that match, and what its button does.
local function result(key: string, name: string, about: string, lines: {string}, count: integer, open: function()): Ui.Node
  local parts: mut {Ui.Node} = { Ui.row{ Ui.text(name, "strong"), Ui.text(about, "soft"), Ui.button("Open", open) } }
  for _, line in ipairs(lines) do
    parts[#parts + 1] = Ui.text(line, "code")
  end
  if count > #lines then
    parts[#parts + 1] = Ui.text("and " .. tostring(count - #lines) .. " more", "soft")
  end
  return Ui.keyed(key, Ui.column(parts))
end

--- What matches `wanted`: the windows first, then the files by name and by what they hold.
local function results(): {Ui.Node}
  local words, pattern = wanted, finder(wanted)
  local all: mut {Ui.Node} = {}
  local _, why = read_windows()
  if why ~= nil then all[1] = Ui.text("The windows were not read: " .. tostring(why), "bad") end
  for _, one in ipairs(windows) do
    local lines, count = lines_with(one.text, pattern)
    if count > 0 or pattern:find(one.title) ~= nil then
      all[#all + 1] = result("window " .. tostring(one.window), one.title, "window", lines, count, function()
        Ui.show(one.window, if count > 0 then { find = words } else {} end)
      end)
    end
  end
  for _, path in ipairs(all_paths()) do
    if #all >= MOST then
      all[#all + 1] = Ui.text("There is more: say more of what you look for.", "soft")
      break
    end
    local text = text_of(path)
    local lines, count = lines_with(text or "", pattern)
    if count > 0 or pattern:find(path) ~= nil then
      all[#all + 1] = result("file " .. path, path, "file", lines, count, function()
        if text ~= nil then
          Ui.edit(path, if count > 0 then { find = words } else {} end)
        else
          Ui.open("./" .. path)
        end
      end)
    end
  end
  return all
end

Ui.run{
  title = "Search",
  changed = function(_: string) stale = true end,
  draw = function(): Ui.Node
    local parts: mut {Ui.Node} = { Ui.field("", wanted, { hint = "Search all windows and files", change = function(text: string)
      wanted = String.trim(String.as_utf8(String.cut(text, WORDS_MOST)))
    end }) }
    if #wanted >= LEAST then
      local all = results()
      if #all == 0 then all = { Ui.text("Nothing has that in it.", "soft") } end
      for _, one in ipairs(all) do
        parts[#parts + 1] = one
      end
    end
    return Ui.column(parts)
  end,
}
