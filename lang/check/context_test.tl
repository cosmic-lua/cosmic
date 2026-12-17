--- Tests of [`lang.check.context`]: the memo of `members_of` keeps a list per store and type, a list read through an
--- alias with no body yet is not kept, and every list goes once a store takes types back ([`Types.taken_back`]).
local Context = require("lang.check.context")
local Test = require("cosmic.test")
local Types = require("lang.types")

Test.policy{}

local members_of = Context.members_of

--- The members of `t` as display text, in order.
local function shown(store: Types.Store, t: Types.Type): string
  local names: mut {string} = {}
  for i, m in ipairs(members_of(store, t)) do
    names[i] = Types.display(m)
  end
  return table.concat(names, " ")
end

local function test_a_list_asked_for_again_is_the_one_kept()
  local s = Types.new()
  local u = s:union({ s.string, s.integer, s:atom("nil") })
  local first = members_of(s, u)
  assert(members_of(s, u) == first, "the second ask finds the list kept")
  assert(#first == 3, shown(s, u))
end

local function test_a_list_read_through_an_alias_with_no_body_is_read_again_once_it_has_one()
  local s = Types.new()
  local decl = s:declare("alias", "m", { "V" }, 0)
  local v = s:named(decl, {})
  local u = s:union({ v, s.boolean })
  assert(shown(s, v) == "V", shown(s, v))
  local early = members_of(s, u)
  assert(#early == 2, shown(s, u))
  s:define(decl, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {}, alias = s:union({ s.string, s.integer }) })
  assert(#members_of(s, v) == 2, shown(s, v))
  local later = members_of(s, u)
  assert(later ~= early and #later == 3, shown(s, u))
end

local function test_a_refused_decode_drops_every_list_kept()
  local s = Types.new()
  local u = s:union({ s.string, s.integer })
  local before = members_of(s, u)
  local count = Types.taken_back()
  local t, why = s:decode("(array frob)")
  assert(t == nil and why ~= "", "the text is refused")
  assert(Types.taken_back() > count, "a refused decode takes back")
  local after = members_of(s, u)
  assert(after ~= before, "the list is made again")
  assert(#after == #before and after[1] == before[1] and after[2] == before[2], shown(s, u))
end

local function test_a_forget_drops_every_list_kept()
  local s = Types.new()
  local old = s:declare("alias", "m", { "A" }, 0)
  s:define(old, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {}, alias = s:union({ s.string, s.integer }) })
  local u = s:union({ s.string, s.boolean })
  local before = members_of(s, u)
  local count = Types.taken_back()
  Types.forget(s, { old })
  assert(Types.taken_back() > count, "a forget takes back")
  local after = members_of(s, u)
  assert(after ~= before and #after == 2, shown(s, u))
end

local function test_a_type_of_another_store_with_the_same_id_is_not_given_the_list_kept()
  local first = Types.new()
  local second = Types.new()
  local a = first:union({ first.string, first.integer })
  local b = second:union({ second.string, second.boolean })
  assert(a.id == b.id, "two new stores give their first union the same id")
  assert(#members_of(first, a) == 2)
  local listed = members_of(first, b)
  assert(listed[2] == second.boolean or listed[1] == second.boolean, shown(first, b))
end

local function test_a_dropped_store_makes_its_lists_again()
  local s = Types.new()
  local u = s:union({ s.string, s.integer })
  local before = members_of(s, u)
  Context.drop_members(s)
  assert(members_of(s, u) ~= before, "the list is made again")
end
