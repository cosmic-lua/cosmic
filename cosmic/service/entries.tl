--- @public
--- How programs make, delete and watch what a service keeps in a folder, such as commands, conversations or comments, and a
--- test of that. It is the same in each service, so who knows one knows all. An entry is a folder with an id as its name.
---
--- A program makes an entry by one of two files:
---
--- - `clone`: each open of it makes an entry, and is an open of the entry's `ctl`. It takes settings and commands.
--- - `new`: takes one entry as a text, such as JSON, and makes it if the text is right. A text that it refuses makes none.
---
--- In both, a read gives the id of the new entry, alone on the first line: `{ read id; cat $id/data; } < clone`. With
--- `<>` in place of `<`, the program can write to it too.
---
--- An entry is there as long as a program has one of its files open, as a connection is, or until somebody deletes it. Where
--- entries stay, the folder has more:
---
--- - `rm -r ID` deletes an entry, with all that the service keeps for it. A service whose entries cannot be deleted, such as
---   the pull requests of GitHub, refuses this.
--- - `event`: a read waits for the next change, and gives a line of JSON with `id` and `op` ([`Service.changes`]). Each
---   program gets the changes since it opened the file, so open it before you read the rest. An `op` is:
---     - `new`: the entry is in the listing
---     - `del`: it was deleted
---     - `closed`: the listing leaves it out from now on, and its files are still there. `archive/`, if the folder has it,
---       lists these
---     - `open`: it is in the listing again
---
---   A service can have more of them. A program ignores those that it does not know.
---
--- One service differs: the snapshots of [`cosmic.volume.srv`] have a date as their name, and its `new` gives a path. It has no
--- `event`. `rm -r` deletes a snapshot as it does an entry.
---
--- The files of an entry, if it has them:
---
--- - `ctl`: a read gives the id alone on the first line if `clone` made it, and the settings. A write takes commands
---   ([`Service.control`]).
--- - `log`, or another file that only grows, and beside it `event`, which says so: `{"file":"log","size":120}`
---   ([`Service.event`]). So a line of an `event` has `id` and `op` for an entry, and `file` for a file.
---   An `event` can tell of other files too, such as `{"file":"status"}`: read that file again.
--- - In each line of JSON, `by` is who wrote or made this, and `at` is when.
---
--- [`Entries.check`] tests a service. Call it in a test of the service:
---
---     Poll.run(function()
---       local files <close> = assert(Directory.serve(tmp .. "/jobs", jobs.at))
---       Entries.check(tmp .. "/jobs", { text = "dir /tmp\n" })
---     end)
---
--- A service with conversations has more files that are the same in each ([`cosmic.service.conversations`]).

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local checks = require("internal.cosmic.service_check")

local record Entries
  --- What [`Entries.check`] takes.
  record How
    --- What is written to make an entry: a text that `new` takes, or lines of `ctl` after which the entry of `clone` stays.
    --- Nothing is written if nil.
    text?: string
    --- The file that makes an entry. If nil, it is `clone`, or `new` where there is no `clone`.
    makes?: string
    --- The line of `ctl` that closes an entry, such as `archive`. That is not tested if nil.
    closes?: string
    --- Whether entries cannot be deleted. `rm -r` must then refuse it.
    stays?: boolean
    --- How long an answer or a change may take: 10 seconds if nil.
    timeout_ns?: integer
  end
end

--- Waits until the folder at `at` lists `id`, or does not.
local function becomes(at: string, id: string, listed: boolean, most: integer, why: string)
  local by = Clock.monotonic_ns() + most
  while checks.lists(at, id) ~= listed do
    if Clock.monotonic_ns() > by then checks.wrong(id, why) end
    local slept, cancelled = Clock.sleep(Clock.ms(5))
    if slept == nil then checks.wrong(id, tostring(cancelled)) end
  end
end

--- Tests the service whose folder is at `at`, and raises an error that names the file which is not as it must be. It makes an
--- entry, and deletes it if the service can. So use a service that is only for the test. No other program may change an entry
--- meanwhile. Call this in a task of [`Poll.run`].
function Entries.check(at: string, how: Entries.How)
  local most = how.timeout_ns or checks.LONG
  local stays = checks.lists(at, "event")
  local makes = how.makes or (if checks.lists(at, "clone") then "clone" else "new" end)
  local events = if stays then checks.watch(at, most) else nil end
  local again = if stays then checks.watch(at, most) else nil end
  local _ <close> = Defer.new(function()
    if events ~= nil then
      local _, _ = events.file:close()
    end
    if again ~= nil then
      local _, _ = again.file:close()
    end
  end)

  local made = checks.make(at, makes, how.text or "", most)
  local id = made.id
  if events ~= nil then events:expect(id, "new") end
  if again ~= nil then again:gives_again() end
  if not checks.lists(at, id) then checks.wrong(id, "is not in the listing") end
  if checks.lists(at .. "/" .. id, "ctl") then
    local ctl = id .. "/ctl"
    if makes == "clone" and checks.text_of(at, ctl):match("^([^\n]*)\n") ~= id then
      checks.wrong(ctl, "does not have the id alone on its first line")
    end
    local taken, _ = Fs.append(at .. "/" .. ctl, "none-of-these\n")
    if taken ~= nil then
      checks.wrong(ctl, "takes a command that there is not")
    end
  end

  if events ~= nil and how.closes ~= nil then
    checks.put(at, id .. "/ctl", how.closes .. "\n")
    events:expect(id, "closed")
    if checks.lists(at, id) then checks.wrong(id, "is closed and in the listing") end
    if checks.lists(at, "archive") and not checks.lists(at .. "/archive", id) then
      checks.wrong(id, "is closed and not in `archive`")
    end
  end

  if how.stays == true then
    local gone, _ = sys.rmdir(at .. "/" .. id)
    if gone then checks.wrong(id, "was deleted, and the service says that this cannot be") end
  end
  if events == nil then
    local closed, unclosed = sys.close(made.fd)
    if not closed then checks.wrong(makes, tostring(unclosed)) end
    becomes(at, id, false, most, "is still there, and no program has a file of it open")
  elseif how.stays == true then
    if not checks.lists(at, id) then
      checks.wrong(id, "is gone after a deletion that was refused")
    end
  else
    local gone, why, errno = sys.rmdir(at .. "/" .. id)
    if not gone then
      checks.wrong(id, ("`rm -r` does not delete it: %s (%d)"):format(tostring(why), errno))
    end
    events:expect(id, "del")
    if checks.lists(at, id) or Fs.stat(at .. "/" .. id) ~= nil then
      checks.wrong(id, "is still there after `rm -r`")
    end
    if makes == "clone" and how.text ~= nil then
      local written, _ = sys.write(made.fd, how.text)
      if written ~= nil then checks.wrong(id .. "/ctl", "takes a line after `rm -r`") end
    end
  end
  if events ~= nil then
    -- A file that refused a write can say so again when it is closed.
    local _, _ = sys.close(made.fd)
  end
end

return Entries
