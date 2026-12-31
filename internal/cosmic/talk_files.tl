--- Internal: the files of conversations with agents, as [`cosmic.agent.service`] and [`cosmic.agent.files`] both have them:
--- a text that grows while programs read it, the open `ctl` and `cons`, and the tree of `new` and the ids.

local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")

--- A text that only grows. A read at its end waits for more.
local class Growing
  --- The pieces, and where each begins.
  pieces: mut {string}
  starts: mut {integer}
  mut size: integer
  --- Whether nothing more comes, and why that is where it is no good end.
  mut ended: boolean
  mut why?: string
  news: Poll.Waiters

  function add(self, piece: string)
    if self.ended or piece == "" then return end
    self.pieces[#self.pieces + 1] = piece
    self.starts[#self.starts + 1] = self.size
    self.size = self.size + #piece
    self.news:wake()
  end

  --- Ends the text. A read past what is there then gives "", or fails with `why`.
  function finish(self, why?: string)
    if self.ended then return end
    self.ended, self.why = true, why
    self.news:wake()
  end

  --- Returns at most `count` bytes from `at` on, once there is one.
  function read(self, at: integer, count: integer): (string) | (nil, Failure)
    while at >= self.size do
      if self.ended then
        local why = self.why
        if why ~= nil then return nil, Failure.new(why) end
        return ""
      end
      local more, cancelled = self.news:wait()
      if more == nil then return nil, cancelled end
    end
    -- The last piece that begins at `at` or before it.
    local low, high = 1, #self.pieces
    while low < high do
      local middle = (low + high + 1) // 2
      if self.starts[middle]! <= at then low = middle else high = middle - 1 end
    end
    local got: mut {string} = { self.pieces[low]!:sub(at - self.starts[low]! + 1, at - self.starts[low]! + count) }
    local left = count - #got[1]!
    while left > 0 and low < #self.pieces do
      low = low + 1
      got[#got + 1] = self.pieces[low]!:sub(1, left)
      left = left - #got[#got]!
    end
    return table.concat(got)
  end
end

--- What a line of `ctl` does.
local type Stop = function(): (true) | (nil, Failure)
local type Set = function(name: string, value: string): (true) | (nil, Failure)

--- Opens a file of the conversation `talk`.
local type Opens<T is Some> = function(talk: T): (Directory.Open) | (nil, Failure)

--- What a tree of conversations is made from.
local record Spec<T is Some>
  --- The ids of all conversations.
  ids: function(): ({string}) | (nil, Failure)
  find: function(id: string): T?
  --- Begins a conversation, for a file of `new`.
  begin: function(): (T) | (nil, Failure)
  --- Opens a file of a conversation, by its name.
  files: {string: Opens<T>}
  --- The files beside the conversations.
  beside?: {string: Directory.File}
end

local record TalkFiles
  type Growing = Growing
  type Spec<T is Some> = Spec<T>
  type Opens<T is Some> = Opens<T>
end

function TalkFiles.growing(): Growing
  return { pieces = {}, starts = {}, size = 0, ended = false, why = nil, news = Poll.waiters("a text that grows is waited for in a task of Poll.run") }
end

--- Returns 8 letters and digits: a letter first, and at least one digit, so that it is not a word.
function TalkFiles.new_id(): (string) | (nil, Failure)
  while true do
    local bytes, dry = Rand.entropy(8)
    if bytes == nil then return nil, dry end
    local id = bytes:gsub("()(.)", function(at: integer, one: string): string
      local n = one:byte()! % (if at == 1 then 26 else 36 end) + 1
      return ("abcdefghijklmnopqrstuvwxyz0123456789"):sub(n, n)
    end)
    if id:find("%d") ~= nil then return id end
  end
end

--- An open file that only holds `text`.
function TalkFiles.still(text: string): Directory.Open
  return { read = function(at: integer, count: integer): string return text:sub(at + 1, at + count) end }
end

--- An open `ctl` of the conversation `id`. `stop` and `set` do what its lines say.
function TalkFiles.ctl(id: string, settings: {string: string}, stop: Stop, set: Set): Directory.Open
  local lines: mut {string} = {}
  for name, value in pairs(settings) do
    lines[#lines + 1] = name .. " " .. value .. "\n"
  end
  table.sort(lines)
  return {
    read = TalkFiles.still("id " .. id .. "\n" .. table.concat(lines)).read,
    write = function(data: string): (true) | (nil, Failure)
      for line in data:gmatch("[^\n]+") do
        local name, value = line:match("^(%l+) +(.*)$")
        if line ~= "stop" and (name == nil or name == "id") then
          return nil, Failure.new(("ctl takes stop, or a setting such as `model opus`, not %q"):format(line))
        end
        local does = if line == "stop" then stop else function(): (true) | (nil, Failure) return set(name!, value!) end end
        local done, why = does()
        if done == nil then return nil, why end
      end
      return true
    end,
  }
end

--- An open `cons`. `last` is what the answer to the last text comes to, and `ask` takes a text and returns the same for it.
function TalkFiles.cons(last: Growing?, ask: function(text: string): Growing): Directory.Open
  local written: mut {string} = {}
  local answer, read = last, 0
  local function send()
    -- Without the newlines at its end, as `$(...)` has it, so that `echo` can write it.
    local text = table.concat(written):gsub("\n+$", "")
    written = {}
    if text == "" then return end
    answer, read = ask(text), 0
  end
  return {
    read = function(_: integer, count: integer): (string) | (nil, Failure)
      send()
      local its = answer
      if its == nil then return "" end
      local got, why = its:read(read, count)
      if got == nil then return nil, why end
      read = read + #got
      return got
    end,
    write = function(data: string): true
      written[#written + 1] = data
      return true
    end,
    close = send,
  }
end

--- The tree of `spec`, for [`Directory.serve`].
function TalkFiles.tree<T is Some>(spec: Spec<T>): function(path: string): Directory.File?
  local besides: {string: Directory.File} = spec.beside or {}
  local names: mut {string} = {}
  for name in pairs(spec.files) do
    names[#names + 1] = name
  end
  return function(path: string): Directory.File?
    if path == "" then
      return { names = function(): ({string}) | (nil, Failure)
        local ids, why = spec.ids()
        if ids == nil then return nil, why end
        local all: mut {string} = { "new", table.unpack(ids) }
        for name in pairs(besides) do
          all[#all + 1] = name
        end
        return all
      end }
    end
    local beside = besides[path]
    if beside ~= nil then return beside end
    local id, name = path:match("^([^/]+)/?(.*)$")
    if id == nil then return nil end
    local talk = if id == "new" then nil else spec.find(id) end
    if id ~= "new" and talk == nil then return nil end
    if name == "" then return { names = function(): {string} return names end } end
    local opens = spec.files[name!]
    if opens == nil then return nil end
    return { open = function(_: Directory.How): (Directory.Open) | (nil, Failure)
      if talk ~= nil then return opens(talk) end
      local begun, why = spec.begin()
      if begun == nil then return nil, why end
      return opens(begun)
    end }
  end
end

return TalkFiles
