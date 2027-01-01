--- @public
--- What the files of a service are if it has conversations, such as comments on texts or pull requests, and a test of them. In
--- Plan 9 the files are the interface: a program that knows these works with each such service, and takes the folder as an
--- argument.
---
--- The folder has:
---
--- - `index`: a line of JSON for each open conversation, with `id`, `state` and `at`. The `id` is a string, also if it is a
---   number, because it is the name of the folder.
--- - `new`: takes one conversation as JSON. If the file stays open, a read then gives its id on a line.
--- - `event`: a read waits for the next change, and gives a line of JSON with `id` and `op`. Each program gets the changes
---   since it opened the file. So open it before you read `index`. An `op` is `new`, `said`, `closed` or `open`. A service
---   that can delete a conversation says `del`. A text that came with `new` gives no `said`.
--- - `ID/`: a folder for each conversation. The listing leaves out the closed ones, but their files are still there.
--- - `ID/said`: what was said ([`Service.posts`] makes such a file), a line of JSON for each text, with `at` and `text`. What a program writes until it closes the
---   file is one more text, with `>` and with `>>`. White space alone is no text. A text for a closed conversation can open
---   it again or be added to it, and `event` says which. A service can also refuse it.
--- - `ID/ctl`: a read gives the line `state open` or `state closed`, and a write takes it. A service can refuse to open some
---   conversations again, such as a merged pull request.
---
--- `at` is a time as [`Time.parse_rfc3339`] reads it. In `index` it is when the conversation began, or when it was last
--- changed. Each line can have `by`, a string that says who wrote this. Without it, the service does not know, or it was
--- the person who uses the machine.
---
--- A write that fails has changed nothing. After one that succeeds, the next read of each file has the change, and `event`
--- gives it at once.
---
--- A service can have more files, more fields, more lines in `ctl` and other values of `op`. A program ignores those that
--- it does not know.
---
--- [`Conversations.check`] tests a service. Call it in a test of the service:
---
---     Poll.run(function()
---       local files <close> = assert(Directory.serve(tmp .. "/notes", notes.at))
---       Conversations.check(tmp .. "/notes", '{"text":"hello"}')
---     end)

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Time = require("cosmic.time")

local record Conversations
end

--- How long [`Conversations.check`] waits for a line of `event` if the caller does not say.
local LONG <const> = Clock.seconds(10)
--- A text of two lines, which is one text in `said`.
local WORDS <const> = "one\ntwo \u{e9}"

--- Fails the test, because the file `name` is not as the contract says.
local function wrong(name: string, why: string): never
  error(("%s: %s"):format(name, why), 0)
end

--- Returns the text of `name` below the folder `at`.
local function text_of(at: string, name: string): string
  local text, why = Fs.read(at .. "/" .. name)
  if text == nil then wrong(name, tostring(why)) end
  return text
end

--- Returns the JSON object in each line of `name`.
local function objects(at: string, name: string): {{string: Json.Value}}
  local text = text_of(at, name)
  if text ~= "" and text:sub(-1) ~= "\n" then wrong(name, "the last line has no end") end
  local out: mut {{string: Json.Value}} = {}
  for line in text:gmatch("([^\n]*)\n") do
    local object, why = Json.decode_object(line)
    if object == nil then
      wrong(name, ("the line %q is not a JSON object: %s"):format(line, tostring(why)))
    end
    out[#out + 1] = object
  end
  return out
end

--- Checks the fields that a line of `index` and one of `said` have in common.
local function check_origin(name: string, object: {string: Json.Value})
  local at, by = object["at"], object["by"]
  if not (at is string) or Time.parse_rfc3339(at) == nil then wrong(name, "`at` is not a time") end
  if by ~= nil and not (by is string) then wrong(name, "`by` is not a string") end
end

--- Returns the number of lines that `index` has for the conversation `id`, after a check of all lines.
local function indexed(at: string, id: string): integer
  local found = 0
  for _, object in ipairs(objects(at, "index")) do
    local its = object["id"]
    if not (its is string) then wrong("index", "the `id` of a line is not a string") end
    if object["state"] ~= "open" then
      wrong("index", its .. " is listed and its `state` is not open")
    end
    check_origin("index", object)
    if its == id then found = found + 1 end
  end
  return found
end

--- Returns whether the folder at `at` lists `name`.
local function lists(at: string, name: string): boolean
  local names, why = Fs.list(at)
  if names == nil then wrong(at, tostring(why)) end
  for _, one in ipairs(names) do
    if one == name then return true end
  end
  return false
end

--- Returns the texts of the conversation `id`.
local function texts(at: string, id: string): {string}
  local name = id .. "/said"
  local out: mut {string} = {}
  for _, object in ipairs(objects(at, name)) do
    local text = object["text"]
    if not (text is string) then wrong(name, "a line has no `text`") end
    check_origin(name, object)
    out[#out + 1] = text
  end
  return out
end

--- Writes `text` to `name`, which must take it.
local function put(at: string, name: string, text: string)
  local done, why = Fs.append(at .. "/" .. name, text)
  if done == nil then wrong(name, ("refuses %q: %s"):format(text, tostring(why))) end
end

--- Writes each of `parts` to `name`, in one open of it.
local function put_parts(at: string, name: string, parts: {string})
  local fd, unopened = sys.open(at .. "/" .. name, sys.O_WRONLY | sys.O_APPEND)
  if fd == nil then wrong(name, tostring(unopened)) end
  local why: string? = nil
  for _, part in ipairs(parts) do
    local written, unwritten = sys.write(fd, part)
    if written == nil then why = tostring(unwritten) end
  end
  local closed, unclosed = sys.close(fd)
  if not closed then why = why or tostring(unclosed) end
  if why ~= nil then wrong(name, "refuses a text in two writes: " .. why) end
end

--- Writes `text` to `name`, which must refuse it.
local function refused(at: string, name: string, text: string)
  if Fs.append(at .. "/" .. name, text) ~= nil then wrong(name, ("takes %q"):format(text)) end
end

--- Checks that `ctl` of the conversation `id` says `state`.
local function has_state(at: string, id: string, state: string)
  if ("\n" .. text_of(at, id .. "/ctl")):find("\nstate " .. state .. "\n", 1, true) == nil then
    wrong(id .. "/ctl", "has no line `state " .. state .. "`")
  end
end

--- One program that has `event` open.
local class Watch
  file: Fs.File
  mut rest: string
  --- How long a change may take.
  most: integer

  --- Returns the next line, or a Failure if none comes until `by`, a time of [`Clock.monotonic_ns`].
  function line(self, by: integer): (string) | (nil, Failure)
    while true do
      local line, rest = self.rest:match("^([^\n]*)\n(.*)$")
      if line ~= nil and rest ~= nil then
        self.rest = rest
        return line
      end
      local data, why: string?, Failure? = nil, nil
      local reader = Poll.spawn(function()
        local got, failed = self.file:read(4096)
        if got == nil then why = failed else data = if got == false then "" else got end end
      end)
      local ended, late = reader:join(math.max(by - Clock.monotonic_ns(), 1))
      if ended == nil then
        reader:cancel()
        return nil, late
      end
      if data == nil then return nil, why or Failure.new("the read failed") end
      if data == "" then return nil, Failure.new("the file ended") end
      self.rest = self.rest .. data!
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
      if what == "new" or what == "said" or what == "closed" or what == "open" then
        wrong("event", ("has `%s` of %s before `%s` of %s"):format(what, its, op, id))
      end
    end
  end
end

local function watch(at: string, most: integer): Watch
  local file, why = Fs.open_read(at .. "/event")
  if file == nil then wrong("event", tostring(why)) end
  return { file = file, rest = "", most = most }
end

--- Makes the conversation `draft`, and returns its id.
local function begin(at: string, draft: string, most: integer): string
  local fd, unopened = sys.open(at .. "/new", sys.O_RDWR)
  if fd == nil then wrong("new", tostring(unopened)) end
  local answer, why: string, string? = "", nil
  local asker = Poll.spawn(function()
    local written, unwritten = sys.write(fd, draft)
    if written == nil then
      why = unwritten
      return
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
  local closed, unclosed = sys.close(fd)
  local failed = why
  if failed ~= nil then wrong("new", failed) end
  if not closed then wrong("new", tostring(unclosed)) end
  local id = answer:match("^([^/%c%s]+)\n$")
  if id == nil then wrong("new", ("the answer %q is not an id on a line"):format(answer)) end
  return id
end

--- Checks that `said` of the conversation `id` has the texts `wanted`.
local function has_texts(at: string, id: string, wanted: {string}, after: string)
  local now = texts(at, id)
  local same = #now == #wanted
  for i, text in ipairs(wanted) do
    same = same and now[i] == text
  end
  if not same then
    wrong(id .. "/said", ("has not the right texts after %s: %q"):format(after, table.concat(now, "|")))
  end
end

--- Checks that the conversation `id` is open in each file, or closed in each file.
local function is_all(at: string, id: string, state: string)
  has_state(at, id, state)
  local wanted = if state == "open" then 1 else 0 end
  local lines = indexed(at, id)
  if lines ~= wanted then
    wrong("index", ("has %d lines for %s, which is %s"):format(lines, id, state))
  end
  if lists(at, id) ~= (state == "open") then
    wrong(id, if state == "open" then "is open and not in the listing" else "is closed and in the listing" end)
  end
end

--- Tests the service whose folder is at `at`, and raises an error that names the file which is not as it must be. `draft`
--- is the JSON of a conversation that `new` takes. The test speaks in it, closes it, opens it again and closes it, and then
--- makes another one from the same `draft`. Both stay there. So use a service that is only for the test, and for one that
--- speaks to another server, a fake of that server. No other program may change a conversation meanwhile. `timeout_ns` is
--- how long `new` may take to answer, and how long a change may take until `event` has it: 10 seconds if nil. Call this in a
--- task of [`Poll.run`].
function Conversations.check(at: string, draft: string, timeout_ns?: integer)
  local most = timeout_ns or LONG
  for _, name in ipairs({ "index", "new", "event" }) do
    if not lists(at, name) then wrong(name, "is not in the listing") end
  end
  local events = watch(at, most)
  local _file <close> = events.file

  local index = text_of(at, "index")
  refused(at, "new", "this is no JSON")
  if text_of(at, "index") ~= index then wrong("new", "has made a conversation that it refused") end
  local id = begin(at, draft, most)
  events:expect(id, "new")
  is_all(at, id, "open")

  local first = texts(at, id)
  local said = table.move(first, 1, #first, 1, {})
  put(at, id .. "/said", WORDS .. "\n")
  events:expect(id, "said")
  said[#said + 1] = WORDS
  has_texts(at, id, said, "a text of two lines")
  local written, why = Fs.write(at .. "/" .. id .. "/said", "three")
  if written == nil then wrong(id .. "/said", "refuses a write with `>`: " .. tostring(why)) end
  events:expect(id, "said")
  said[#said + 1] = "three"
  has_texts(at, id, said, "a write with `>`")
  put_parts(at, id .. "/said", { "four\n", "five\n" })
  events:expect(id, "said")
  said[#said + 1] = "four\nfive"
  has_texts(at, id, said, "a text in two writes")
  put(at, id .. "/said", " \n")
  has_texts(at, id, said, "white space alone")

  refused(at, id .. "/ctl", "state none-of-these\n")
  is_all(at, id, "open")
  -- Who opens `event` now gets nothing of what was before.
  local later = watch(at, most)
  local _later_file <close> = later.file
  for _, state in ipairs({ "closed", "open", "closed" }) do
    put(at, id .. "/ctl", "state " .. state .. "\n")
    events:expect(id, state)
    later:expect(id, state)
    is_all(at, id, state)
    has_texts(at, id, said, "`state " .. state .. "`")
  end

  -- A program that does not want the id only writes. The first conversation is closed now, because a service can refuse two
  -- that are the same.
  local lines = #objects(at, "index")
  put(at, "new", draft)
  if #objects(at, "index") ~= lines + 1 then
    wrong("new", "makes no conversation for a program that reads no id")
  end
end

return Conversations
