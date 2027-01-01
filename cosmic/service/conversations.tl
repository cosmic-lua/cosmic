--- @public
--- What the files of a service are if it has conversations, such as comments on texts or pull requests, and a test of them. In
--- Plan 9 the files are the interface: a program that knows these works with each such service, and takes the folder as an
--- argument.
---
--- The conversations are entries as [`cosmic.service.entries`] has them, which says how each service makes, deletes and
--- watches what it keeps. The folder has:
---
--- - `index`: a line of JSON for each open conversation, with `id`, `state` and `at`. The `id` is a string, also if it is a
---   number, because it is the name of the folder.
--- - `new`: takes one conversation as JSON. If the file stays open, a read then gives its id on a line.
--- - `event`: a read waits for the next change, and gives a line of JSON with `id` and `op`. Each program gets the changes
---   since it opened the file. So open it before you read `index`. An `op` is `new`, `said`, `closed` or `open`. A text that came with `new` gives no `said`.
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

local Fs = require("cosmic.fs")
local type Json = require("cosmic.json")
local sys = require("cosmic.sys")
local Time = require("cosmic.time")
local checks = require("internal.cosmic.service_check")

local record Conversations
end

--- A text of two lines, which is one text in `said`.
local WORDS <const> = "one\ntwo \u{e9}"

--- Checks the fields that a line of `index` and one of `said` have in common.
local function check_origin(name: string, object: {string: Json.Value})
  local at, by = object["at"], object["by"]
  if not (at is string) or Time.parse_rfc3339(at) == nil then
    checks.wrong(name, "`at` is not a time")
  end
  if by ~= nil and not (by is string) then checks.wrong(name, "`by` is not a string") end
end

--- Returns the number of lines that `index` has for the conversation `id`, after a check of all lines.
local function indexed(at: string, id: string): integer
  local found = 0
  for _, object in ipairs(checks.objects(at, "index")) do
    local its = object["id"]
    if not (its is string) then checks.wrong("index", "the `id` of a line is not a string") end
    if object["state"] ~= "open" then
      checks.wrong("index", its .. " is listed and its `state` is not open")
    end
    check_origin("index", object)
    if its == id then found = found + 1 end
  end
  return found
end

--- Returns the texts of the conversation `id`.
local function texts(at: string, id: string): {string}
  local name = id .. "/said"
  local out: mut {string} = {}
  for _, object in ipairs(checks.objects(at, name)) do
    local text = object["text"]
    if not (text is string) then checks.wrong(name, "a line has no `text`") end
    check_origin(name, object)
    out[#out + 1] = text
  end
  return out
end

--- Writes each of `parts` to `name`, in one open of it.
local function put_parts(at: string, name: string, parts: {string})
  local fd, unopened = sys.open(at .. "/" .. name, sys.O_WRONLY | sys.O_APPEND)
  if fd == nil then checks.wrong(name, tostring(unopened)) end
  local why: string? = nil
  for _, part in ipairs(parts) do
    local written, unwritten = sys.write(fd, part)
    if written == nil then why = tostring(unwritten) end
  end
  local closed, unclosed = sys.close(fd)
  if not closed then why = why or tostring(unclosed) end
  if why ~= nil then checks.wrong(name, "refuses a text in two writes: " .. why) end
end

--- Checks that `ctl` of the conversation `id` says `state`.
local function has_state(at: string, id: string, state: string)
  if ("\n" .. checks.text_of(at, id .. "/ctl")):find("\nstate " .. state .. "\n", 1, true) == nil then
    checks.wrong(id .. "/ctl", "has no line `state " .. state .. "`")
  end
end

--- Checks that `said` of the conversation `id` has the texts `wanted`.
local function has_texts(at: string, id: string, wanted: {string}, after: string)
  local now = texts(at, id)
  local same = #now == #wanted
  for i, text in ipairs(wanted) do
    same = same and now[i] == text
  end
  if not same then
    checks.wrong(id .. "/said", ("has not the right texts after %s: %q"):format(after, table.concat(now, "|")))
  end
end

--- Checks that the conversation `id` is open in each file, or closed in each file.
local function is_all(at: string, id: string, state: string)
  has_state(at, id, state)
  local wanted = if state == "open" then 1 else 0 end
  local lines = indexed(at, id)
  if lines ~= wanted then
    checks.wrong("index", ("has %d lines for %s, which is %s"):format(lines, id, state))
  end
  if checks.lists(at, id) ~= (state == "open") then
    checks.wrong(id, if state == "open" then "is open and not in the listing" else "is closed and in the listing" end)
  end
end

--- Tests the service whose folder is at `at`, and raises an error that names the file which is not as it must be. `draft`
--- is the JSON of a conversation that `new` takes. The test speaks in it, closes it, opens it again and closes it, and then
--- makes another one from the same `draft`. Both stay there. So use a service that is only for the test, and for one that
--- speaks to another server, a fake of that server. No other program may change a conversation meanwhile. `timeout_ns` is
--- how long `new` may take to answer, and how long a change may take until `event` has it: 10 seconds if nil. Call this in a
--- task of [`Poll.run`].
function Conversations.check(at: string, draft: string, timeout_ns?: integer)
  local most = timeout_ns or checks.LONG
  for _, name in ipairs({ "index", "new", "event" }) do
    if not checks.lists(at, name) then checks.wrong(name, "is not in the listing") end
  end
  local events = checks.watch(at, most)
  local _file <close> = events.file

  local index = checks.text_of(at, "index")
  checks.refused(at, "new", "this is no JSON")
  if checks.text_of(at, "index") ~= index then
    checks.wrong("new", "has made a conversation that it refused")
  end
  local made = checks.make(at, "new", draft, most)
  local id = made.id
  local shut, unclosed = sys.close(made.fd)
  if not shut then checks.wrong("new", tostring(unclosed)) end
  events:expect(id, "new")
  is_all(at, id, "open")

  local first = texts(at, id)
  local said = table.move(first, 1, #first, 1, {})
  checks.put(at, id .. "/said", WORDS .. "\n")
  events:expect(id, "said")
  said[#said + 1] = WORDS
  has_texts(at, id, said, "a text of two lines")
  local written, why = Fs.write(at .. "/" .. id .. "/said", "three")
  if written == nil then
    checks.wrong(id .. "/said", "refuses a write with `>`: " .. tostring(why))
  end
  events:expect(id, "said")
  said[#said + 1] = "three"
  has_texts(at, id, said, "a write with `>`")
  put_parts(at, id .. "/said", { "four\n", "five\n" })
  events:expect(id, "said")
  said[#said + 1] = "four\nfive"
  has_texts(at, id, said, "a text in two writes")
  checks.put(at, id .. "/said", " \n")
  has_texts(at, id, said, "white space alone")

  checks.refused(at, id .. "/ctl", "state none-of-these\n")
  is_all(at, id, "open")
  -- Who opens `event` now gets nothing of what was before.
  local later = checks.watch(at, most)
  local _later_file <close> = later.file
  for _, state in ipairs({ "closed", "open", "closed" }) do
    checks.put(at, id .. "/ctl", "state " .. state .. "\n")
    events:expect(id, state)
    later:expect(id, state)
    is_all(at, id, state)
    has_texts(at, id, said, "`state " .. state .. "`")
  end

  -- A program that does not want the id only writes. The first conversation is closed now, because a service can refuse two
  -- that are the same.
  local lines = #checks.objects(at, "index")
  checks.put(at, "new", draft)
  if #checks.objects(at, "index") ~= lines + 1 then
    checks.wrong("new", "makes no conversation for a program that reads no id")
  end
end

return Conversations
