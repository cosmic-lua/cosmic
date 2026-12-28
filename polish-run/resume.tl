--- Goes on with the polish run: asks for each list of [`polish-run/order`] that is not finished, and commits its edits.
--- Cron starts it each hour, so a reboot or the end of the weekly limit does not end the run:
---
---     10 * * * * cd <tree> && flock -n polish-run/.lock bin/cosmic polish-run/resume.tl >> polish-run/.resume.log 2>&1
---
--- With no list left, or before the limit renews, it ends at once. To add work, add a list to `order`. To hold the run,
--- make the file `polish-run/.halt`; the program makes it itself when two lists in a row fail.
--- @tree

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Time = require("cosmic.time")

local DIR <const> = "polish-run/"
local HALT <const> = DIR .. ".halt"
--- When the weekly limit renews, as RFC 3339: there while the run waits for it.
local UNTIL <const> = DIR .. ".until"
--- Will's budget: the run may use half of the weekly limit, so `ask` stops when this is left ([`polish-run/run.sh`]).
local STOP <const> = 0.5
--- A list costs about 0.04. No list is started below this, so that it can end above `STOP`.
local ENOUGH <const> = 0.55

local function say(text: string)
  local _, _ = Fs.stdout:write(Time.format_rfc3339(Clock.now_ns()):sub(1, 16) .. " " .. text .. "\n")
end

local function there(path: string): boolean
  return assert(Fs.status(path)).exists
end

--- Runs `argv` with both of its outputs captured as stdout.
local function run(argv: {string}): Child.Result
  return assert(Child.run(argv, { stdin = "null", stdout = "capture", stderr = "stdout", timeout_ns = Child.FOREVER }))
end

local function git(words: {string}): Child.Result
  local argv: mut {string} = { "/usr/bin/git", "-c", "user.name=Claude", "-c", "user.email=noreply@anthropic.com" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  return run(argv)
end

--- What is left of the weekly limit, from 0 to 1, and when it renews.
local function weekly(): (number, string)
  local agy = assert(Env.get("HOME")) .. "/.local/bin/agy"
  local ran = run({ agy, "usage", "--json" })
  -- Google's quota service often fails with an internal error.
  for _ = 1, 10 do
    if ran.ok then break end
    local _, _ = Clock.sleep(Clock.seconds(5))
    ran = run({ agy, "usage", "--json" })
  end
  local out = ran.stdout or ""
  if not ran.ok then error("agy usage failed: " .. out:sub(1, 300)) end
  local command = Json.object_of(assert(Json.decode_object(out))["command"]) or {}
  local data = Json.object_of(command["data"]) or {}
  for _, group in ipairs(Json.array_of(data["groups"]) or {}) do
    for _, one in ipairs(Json.array_of((Json.object_of(group) or {})["buckets"]) or {}) do
      local bucket = Json.object_of(one) or {}
      local left, reset = bucket["remaining_fraction"], bucket["reset_time"]
      if bucket["id"] == "gemini-weekly" and left is number then
        return left, if reset is string then reset else "" end
      end
    end
  end
  error("agy usage does not name the weekly limit")
end

--- Whether the weekly limit has room for a list. If not, it notes when to look again.
local function has_room(): boolean
  local left, reset = weekly()
  if left >= ENOUGH then return true end
  if reset ~= "" then assert(Fs.write(UNTIL, reset)) end
  say(("no list is started: %.0f%% of the weekly limit is left, the run stops at %.0f%% and starts no list below %.0f%%; it renews at %s")
      :format(left * 100, STOP * 100, ENOUGH * 100, reset))
  return false
end

local function commit(name: string)
  local paths: mut {string} = {}
  for _, ending in ipairs({ ".jsonl", ".log", ".done", ".failed" }) do
    if there(DIR .. name .. ending) then paths[#paths + 1] = DIR .. name .. ending end
  end
  local _ = git({ "add", table.unpack(paths) })
  local kept = git({ "commit", "-q", "-m", "polish run: " .. name, "-m",
    "Co-Authored-By: Claude Code <noreply@anthropic.com>", "--", table.unpack(paths) })
  if not kept.ok then say("commit of " .. name .. " failed: " .. (kept.stdout or "")) end
  -- This branch only, and never by force. Without a login it stays here until there is one.
  local pushed = git({ "-c", "core.askPass=true", "push", "-q", "origin", "HEAD:claude/polish-run" })
  if not pushed.ok then say("not pushed: " .. String.trim(pushed.stdout or "")) end
end

--- The first list of `order` that is not finished. It reads the file each time, so a list that is added is seen.
local function next_list(): string?
  for name in assert(Fs.read(DIR .. "order")):gmatch("%S+") do
    if not there(DIR .. name .. ".done") and not there(DIR .. name .. ".failed") then
      return name
    end
  end
  return nil
end

return function(_: {string}): integer
  if there(HALT) then return 0 end
  if there(UNTIL) then
    if Clock.now_ns() < assert(Time.parse_rfc3339(String.trim(assert(Fs.read(UNTIL))))) then
      return 0
    end
    assert(Fs.remove(UNTIL))
  end
  local failures = 0
  while true do
    if there(HALT) then return 0 end
    local name = next_list()
    if name == nil then return 0 end
    for _ = 1, 2 do
      if there(DIR .. name .. ".done") then break end
      if not has_room() then return 0 end
      local ran = run({ "/bin/sh", DIR .. "run.sh", name })
      say(name .. ": " .. String.trim(ran.stdout or ""))
    end
    if there(DIR .. name .. ".done") then
      failures = 0
    else
      failures = failures + 1
      assert(Fs.write(DIR .. name .. ".failed", "failed twice\n"))
    end
    commit(name)
    if failures == 2 then
      assert(Fs.write(HALT, "two lists in a row failed\n"))
      say("halted: two lists in a row failed")
      return 1
    end
  end
end
