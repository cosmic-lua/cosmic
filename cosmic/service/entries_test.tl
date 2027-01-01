--- The rules for the entries of a service, and the test of them ([`cosmic.service.entries`]).

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local String = require("cosmic.string")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- What a service does wrong, or "" for one that does all as it must.
local type Fault = string

--- Returns a service that keeps its entries in memory until they are deleted, with the fault `fault`.
local function service(fault: Fault): Service.At
  --- Whether each entry is listed, and not closed.
  local there: mut {string: boolean} = {}
  local deleted: mut {string: boolean} = {}
  local changes = Service.changes()
  local made = 0

  local function tell(id: string, op: string)
    if fault ~= "no event " .. op then changes:tell(id, op) end
  end
  local function ctl_of(id: string, named: boolean): Service.At
    local takes: mut {string: Service.Take} = {
      name = function(_: string): (true) | (nil, Failure)
        if deleted[id] == true and fault ~= "ctl after delete" then
          return nil, Failure.new("it was deleted")
        end
        return true
      end,
      close = function(_: string): (true) | (nil, Failure)
        there[id] = fault == "closed is listed"
        tell(id, "closed")
        return true
      end,
    }
    if fault == "ctl takes all" then takes["none-of-these"] = takes["name"]! end
    return Service.control(function(): string
      return if named then id .. "\nname n\n" else "name n\n" end
    end, takes)
  end

  local files: mut {string: Service.At} = {
    clone = Service.file({ open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      made = made + 1
      local id = "a" .. tostring(made)
      if fault ~= "not listed" then there[id] = true end
      tell(id, "new")
      local ctl = assert(ctl_of(id, fault ~= "no id from clone")("", ""))
      return ctl.open!(how)
    end }),
  }
  if fault ~= "no event" then
    files["event"] = Service.file({ mode = 0x124, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      local its = changes:event().open!(how)
      local read = assert(its).read!
      if fault ~= "nothing again" then return its end
      local given = 0
      return { read = function(_: integer, count: integer): (string) | (nil, Failure)
        given = given + 1
        return read(given, count)
      end }
    end })
  end
  return Service.folder(files, {
    names = function(): {string}
      local out: mut {string} = {}
      for id, listed in pairs(there) do
        if listed then out[#out + 1] = id end
      end
      return out
    end,
    find = function(name: string): Service.At?
      return if there[name] ~= nil then Service.folder({ ctl = ctl_of(name, fault ~= "no id in ctl") }) else nil end
    end,
    remove = if fault ~= "no remove" then function(name: string): (true) | (nil, Failure)
      if fault ~= "delete does nothing" then there[name] = nil end
      deleted[name] = true
      tell(name, "del")
      return true
    end else nil end,
  })
end

--- Returns what [`Entries.check`] says of a service with the fault `fault`, or nil if it passes.
local function said_of(tmp: string, fault: Fault, how: Entries.How): string?
  local at = tmp .. "/" .. fault:gsub("[^%w]", "-") .. "-" .. tostring(how.stays)
  local why: string? = nil
  Poll.run(function()
    local _files <close> = assert(Directory.serve(at, service(fault)))
    local ok, raised = pcall(Entries.check, at, how)
    if not ok then why = tostring(raised) end
  end)
  return why
end

local function test_a_service_as_it_must_be_passes(tmp: string)
  local why = said_of(tmp, "", { text = "name n\n", closes = "close" })
  assert(why == nil, why)
  why = said_of(tmp, "no remove", { stays = true })
  assert(why == nil, why)
end

local function test_each_fault_is_found(tmp: string)
  for _, case in ipairs({
      { "not listed", "a1: is not in the listing" },
      { "no id from clone", "clone: the answer \"name n" },
      { "no id in ctl", "a1/ctl: does not have the id alone on its first line" },
      { "ctl takes all", "a1/ctl: takes a command that there is not" },
      { "no event", "a1: is still there, and no program has a file of it open" },
      { "no event new", "event: has no line `new` for a1" },
      { "no event del", "event: has no line `del` for a1" },
      { "no remove", "a1: `rm -r` does not delete it: " },
      { "nothing again", "event: does not give the change again" },
      { "no event closed", "event: has no line `closed` for a1" },
      { "closed is listed", "a1: is closed and in the listing" },
      { "ctl after delete", "a1/ctl: takes a line after `rm -r`" },
      { "delete does nothing", "a1: is still there after `rm -r`" },
  }) do
    local why = said_of(tmp, case[1]!, { text = "name n\n", closes = if case[1]:find("closed", 1, true) ~= nil then "close" else nil end, timeout_ns = Clock.ms(300) })
    assert(why ~= nil and String.starts_with(why, case[2]!), ("%s: %s"):format(case[1]!, tostring(why)))
  end
  local why = said_of(tmp, "", { stays = true })
  assert(why == "a1: was deleted, and the service says that this cannot be", why)
end
