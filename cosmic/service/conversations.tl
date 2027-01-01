--- @public
--- What the files of a service are if it has conversations, such as comments on texts or pull requests, and a test of them. In
--- Plan 9 the files are the interface: a program that knows these works with each such service, and takes the folder as an
--- argument.
---
--- The folder has:
---
--- - `index`: a line of JSON for each open conversation, with `id`, `state` and `at`, which is when it began. `by` is who
---   began it, if the service knows that.
--- - `new`: takes one conversation as JSON. If the file stays open, a read then gives its id on a line.
--- - `event`: a read waits for the next change, and gives a line of JSON with `id` and `op`. Each program gets the changes
---   since it opened the file. So open it before you read `index`. An `op` is `new`, `said`, `closed` or `open`.
--- - `ID/`: a folder for each conversation. The listing leaves out the closed ones, but their files are still there.
--- - `ID/said`: what was said, a line of JSON for each text, with `at`, `text` and `by`. What a program writes until it
---   closes the file is one more text, with `>` and with `>>`. White space alone is no text.
--- - `ID/ctl`: a read gives the line `state open` or `state closed`, and a write takes it.
---
--- A time is as [`Time.parse_rfc3339`] reads it. A write that fails has changed nothing.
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

--- How long a change may take until `event` has it.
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
    if not (its is string) then wrong("index", "a line has no `id`") end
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

  --- Returns the next line, or a Failure if none comes in time.
  function line(self): (string) | (nil, Failure)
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
      local ended, late = reader:join(LONG)
      if ended == nil then
        reader:cancel()
        return nil, late
      end
      if data == nil then return nil, why or Failure.new("the read failed") end
      if data == "" then return nil, Failure.new("the file ended") end
      self.rest = self.rest .. data!
    end
  end

  --- Waits for the change `op` of the conversation `id`. Changes that the contract does not have can come before it. With
  --- `is_first`, no other change that the contract has can.
  function expect(self, id: string, op: string, is_first: boolean)
    while true do
      local line, why = self:line()
      if line == nil then
        wrong("event", ("has no line `%s` for %s: %s"):format(op, id, tostring(why)))
      end
      local object = Json.decode_object(line)
      if object == nil then wrong("event", ("the line %q is not a JSON object"):format(line)) end
      local its, what = object["id"], object["op"]
      if not (its is string) or not (what is string) then
        wrong("event", ("the line %q has no `id` or no `op`"):format(line))
      end
      if its == id and what == op then return end
      if is_first and (what == "new" or what == "said" or what == "closed" or what == "open") then
        wrong("event", ("has `%s` of %s before `%s` of %s"):format(what, its, op, id))
      end
    end
  end
end

local function watch(at: string): Watch
  local file, why = Fs.open_read(at .. "/event")
  if file == nil then wrong("event", tostring(why)) end
  return { file = file, rest = "" }
end

--- Makes the conversation `draft`, and returns its id.
local function begin(at: string, draft: string): string
  local fd, unopened = sys.open(at .. "/new", sys.O_RDWR)
  if fd == nil then wrong("new", tostring(unopened)) end
  local put_in, unwritten = sys.write(fd, draft)
  local answer, unread = sys.read(fd, 4096)
  local closed, unclosed = sys.close(fd)
  if put_in == nil then wrong("new", tostring(unwritten)) end
  if answer == nil then wrong("new", tostring(unread)) end
  if not closed then wrong("new", tostring(unclosed)) end
  local id = answer:match("^([^/%c%s]+)\n$")
  if id == nil then wrong("new", ("the answer %q is not an id on a line"):format(answer)) end
  return id
end

--- Tests the service whose folder is at `at`, and raises an error that names the file which is not as it must be. `draft`
--- is the JSON of a conversation that `new` takes. The test makes one, speaks in it, closes it and opens it again. It stays
--- there, so use a service that is only for the test. No other program may change it meanwhile. Call this in a task of
--- [`Poll.run`].
function Conversations.check(at: string, draft: string)
  for _, name in ipairs({ "index", "new", "event" }) do
    if not lists(at, name) then wrong(name, "is not in the listing") end
  end
  local events = watch(at)
  local _file <close> = events.file

  refused(at, "new", "this is no JSON")
  local id = begin(at, draft)
  events:expect(id, "new", true)
  if indexed(at, id) ~= 1 then
    wrong("index", "has not one line for the new conversation " .. id)
  end
  if not lists(at, id) then wrong(id, "is open and not in the listing") end
  has_state(at, id, "open")

  local before = texts(at, id)
  put(at, id .. "/said", WORDS .. "\n")
  events:expect(id, "said", false)
  local after = texts(at, id)
  if #after ~= #before + 1 or after[#after] ~= WORDS then
    wrong(id .. "/said", "a text of two lines is not one more line at the end")
  end
  local written, why = Fs.write(at .. "/" .. id .. "/said", "three")
  if written == nil then wrong(id .. "/said", "refuses a write with `>`: " .. tostring(why)) end
  after = texts(at, id)
  if #after ~= #before + 2 or after[#after] ~= "three" then
    wrong(id .. "/said", "a write with `>` is not one more line at the end")
  end
  put(at, id .. "/said", " \n")
  if #texts(at, id) ~= #after then wrong(id .. "/said", "white space alone is a text") end

  refused(at, id .. "/ctl", "state none-of-these\n")
  -- Who opens `event` now gets nothing of what was before.
  local later = watch(at)
  local _later_file <close> = later.file
  put(at, id .. "/ctl", "state closed\n")
  events:expect(id, "closed", false)
  later:expect(id, "closed", true)
  if indexed(at, id) ~= 0 then wrong("index", "has the closed conversation " .. id) end
  if lists(at, id) then wrong(id, "is closed and in the listing") end
  has_state(at, id, "closed")
  if #texts(at, id) ~= #after then wrong(id .. "/said", "is not the same after `state closed`") end
  put(at, id .. "/ctl", "state open\n")
  events:expect(id, "open", false)
  later:expect(id, "open", true)
  if indexed(at, id) ~= 1 then
    wrong("index", "has not one line for " .. id .. ", which was opened again")
  end
end

return Conversations
