--- Internal: what the tests of a service have in common ([`cosmic.service.entries`], [`cosmic.service.conversations`]). Each
--- raises an error that begins with the name of the file which is not as it must be.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

--- The changes that mean the same in each service.
local KNOWN <const>: {string: boolean} = { new = true, del = true, said = true, closed = true, open = true }

--- Fails the test, because the file `name` is not as the contract says.
local function wrong(name: string, why: string): never
  error(("%s: %s"):format(name, why), 0)
end

--- One program that has `event` open.
local class Watch
  file: Fs.File
  mut rest: string
  --- How long a change may take.
  most: integer

  --- Returns what the next read gives, or what one at the offset `at` gives. It is a Failure if nothing comes until `by`,
  --- a time of [`Clock.monotonic_ns`].
  function piece(self, by: integer, at?: integer): (string) | (nil, Failure)
    local data, why: string?, string? = nil, nil
    local reader = Poll.spawn(function()
      if at ~= nil then
        data, why = sys.pread(self.file.fd, 4096, at)
      else
        data, why = sys.read(self.file.fd, 4096)
      end
    end)
    local ended, late = reader:join(math.max(by - Clock.monotonic_ns(), 1))
    if ended == nil then
      reader:cancel()
      return nil, late
    end
    if data == nil then return nil, Failure.new(why or "the read failed") end
    return data!
  end

  --- Returns the next line, or a Failure if none comes until `by`, a time of [`Clock.monotonic_ns`].
  function line(self, by: integer): (string) | (nil, Failure)
    while true do
      local line, rest = self.rest:match("^([^\n]*)\n(.*)$")
      if line ~= nil and rest ~= nil then
        self.rest = rest
        return line
      end
      local data, why = self:piece(by)
      if data == nil then return nil, why end
      if data == "" then return nil, Failure.new("the file ended") end
      self.rest = self.rest .. data
    end
  end

  --- Waits for the change `op` of the conversation `id`. Only changes that the contract does not have can come before it.
  function expect(self, id: string, op: string)
    local by = Clock.monotonic_ns() + self.most
    while true do
      local line, why = self:line(by)
      if line == nil then
        wrong("event", ("has no line `%s` for %s: %s"):format(op, id, tostring(why)))
      end
      local object = Json.decode_object(line)
      if object == nil then wrong("event", ("the line %q is not a JSON object"):format(line)) end
      local its, what = object["id"], object["op"]
      if not (its is string) or not (what is string) then
        wrong("event", ("the `id` or the `op` of the line %q is not a string"):format(line))
      end
      if its == id and what == op then return end
      if KNOWN[what] == true then
        wrong("event", ("has `%s` of %s before `%s` of %s"):format(what, its, op, id))
      end
    end
  end

  --- Checks that a read at the same offset as the last one gives the same again: a read that was cancelled as its answer
  --- came did not get it. Something must have happened since the open, and nothing may have been read.
  function gives_again(self)
    local by = Clock.monotonic_ns() + self.most
    local first, why = self:piece(by, 0)
    if first == nil then wrong("event", tostring(why)) end
    local second, lost = self:piece(by, 0)
    if first ~= second then
      wrong("event", "does not give the change again to a read at the same offset: " .. (second or tostring(lost)))
    end
  end
end

local record checks
  --- How long a change or an answer may take if the caller does not say.
  LONG: integer
  --- Fails the test, because the file `name` is not as it must be.
  wrong: function(name: string, why: string): never
  --- One program that has `event` open.
  type Watch = Watch
  --- A new entry.
  record Made
    id: string
    --- The file that made it, still open.
    fd: integer
  end
end

checks.LONG = Clock.seconds(10)

checks.wrong = wrong

--- Returns the text of `name` below the folder `at`.
function checks.text_of(at: string, name: string): string
  local text, why = Fs.read(at .. "/" .. name)
  if text == nil then checks.wrong(name, tostring(why)) end
  return text
end

--- Returns the JSON object in each line of `name`.
function checks.objects(at: string, name: string): {{string: Json.Value}}
  local text = checks.text_of(at, name)
  if text ~= "" and text:sub(-1) ~= "\n" then checks.wrong(name, "the last line has no end") end
  local out: mut {{string: Json.Value}} = {}
  for line in text:gmatch("([^\n]*)\n") do
    local object, why = Json.decode_object(line)
    if object == nil then
      checks.wrong(name, ("the line %q is not a JSON object: %s"):format(line, tostring(why)))
    end
    out[#out + 1] = object
  end
  return out
end

--- Returns whether the folder at `at` lists `name`.
function checks.lists(at: string, name: string): boolean
  local names, why = Fs.list(at)
  if names == nil then checks.wrong(at, tostring(why)) end
  for _, one in ipairs(names) do
    if one == name then return true end
  end
  return false
end

--- Writes `text` to `name`, which must take it.
function checks.put(at: string, name: string, text: string)
  local done, why = Fs.append(at .. "/" .. name, text)
  if done == nil then checks.wrong(name, ("refuses %q: %s"):format(text, tostring(why))) end
end

--- Writes `text` to `name`, which must refuse it.
function checks.refused(at: string, name: string, text: string)
  if Fs.append(at .. "/" .. name, text) ~= nil then
    checks.wrong(name, ("takes %q"):format(text))
  end
end

function checks.watch(at: string, most: integer): checks.Watch
  local file, why = Fs.open_read(at .. "/event")
  if file == nil then checks.wrong("event", tostring(why)) end
  return { file = file, rest = "", most = most }
end

--- Writes `text` to the file `name`, which makes an entry, unless it is "". Its id is on the first line that a read
--- then gives. The caller closes the file. An answer may take `most` nanoseconds.
function checks.make(at: string, name: string, text: string, most: integer): checks.Made
  local fd, unopened = sys.open(at .. "/" .. name, if text ~= "" then sys.O_RDWR else sys.O_RDONLY end)
  if fd == nil then checks.wrong(name, tostring(unopened)) end
  local answer, why: string, string? = "", nil
  local asker = Poll.spawn(function()
    if text ~= "" then
      local written, unwritten = sys.write(fd, text)
      if written == nil then
        why = unwritten
        return
      end
    end
    while answer:find("\n", 1, true) == nil do
      local part, unread = sys.read(fd, 4096)
      if part == nil then
        why = unread
        return
      end
      if part == "" then return end
      answer = answer .. part
    end
  end)
  local ended, late = asker:join(most)
  if ended == nil then
    asker:cancel()
    local _, _ = asker:join()
    why = tostring(late)
  end
  local failed = why
  local id = answer:match("^([^/%c%s]+)\n")
  if failed == nil and id ~= nil then return { id = id, fd = fd } end
  local _, _ = sys.close(fd)
  checks.wrong(name, failed or ("the answer %q does not begin with an id on a line"):format(answer))
end

return checks
