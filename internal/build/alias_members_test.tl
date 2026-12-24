--- The tests of [`internal.cosmic.alias_members`]: a reference that names no type gets false, and a source
--- that cannot be read gets nil and why.
local Failure = require("cosmic.failure")
local Test = require("cosmic.test")
local alias_members = require("internal.cosmic.alias_members")

Test.policy{}

local record Row is alias_members.Declared
  mut module: string
  mut symbol: string
  mut source_symbol: string
  kind: string
  signature: string
end

local function source_with(bound: function(module: string, name: string): (string | false) | (nil, Failure)):
    alias_members.Source<Row>
  return {
    declared = function(_module: string, _name: string): (Row | false) | (nil, Failure)
      return false
    end,
    exported = function(_module: string, _name: string): (Row | false) | (nil, Failure)
      return false
    end,
    bound = bound,
    under = function(_target: Row): ({Row}) | (nil, Failure)
      return {}
    end,
    as_member = function(_owner: Row, member: Row,
                         _name: string, _alias?: string): Row
      return member
    end,
  }
end

local alias: Row = { module = "m", symbol = "A", source_symbol = "A",
  kind = "alias", signature = "type A = Mod.Thing" }

local function test_a_reference_naming_no_type_answers_false()
  local source = source_with(function(_module: string, _name: string): (string | false) | (nil, Failure)
    return false
  end)
  local found, why = alias_members.resolved(source, alias, "Mod.Thing")
  assert(found == false, tostring(why))
  local named, named_why = alias_members.named(source, { alias }, "member")
  assert(named ~= nil and #named == 0, tostring(named_why))
end

local function test_a_source_that_cannot_be_read_says_why()
  local source = source_with(function(_module: string, _name: string): (string | false) | (nil, Failure)
    return nil, Failure.new("rows unreadable")
  end)
  local found, why = alias_members.resolved(source, alias, "Mod.Thing")
  assert(found == nil and why.message == "rows unreadable", tostring(why))
  local named, named_why = alias_members.named(source, { alias }, "member")
  assert(named == nil and named_why.message == "rows unreadable", tostring(named_why))
end
