--- Maps framework attributes (such as htmx's `hx-*`) to slot rules by looking up data from dialect modules shaped
--- like [`Template.Dialect`]. A template with `{{use htmx}}` uses the base `html` dialect (the always-on refusals)
--- and each dialect it names. An attribute with no matching rule is plain. Callers reach this through
--- [`cosmic.template`], which also accepts custom dialects in the same shape.
---
--- Names match in lower case (the tokenizer lower-cases attribute names). A `data-` prefix also matches when the
--- remainder begins with a family listed by one of the dialects (`data-hx-get` matches `hx-get`, as the framework
--- reads it). Exact names are tried first, then the longest matching prefix.
--- @public

local Failure = require("cosmic.failure")
local base = require("cosmic.template.dialect.html")
local htmx = require("cosmic.template.dialect.htmx")
local types = require("cosmic.template.types")

local type Rule = types.Rule

local record Dialect
  --- The merged rules of a template's dialects.
  record Table
    --- Returns the rule for the lower-case attribute `attr`, or nil when the dialects have no rule for it.
    classify: function(self: Table, attr: string): Rule?
    --- The rule of each attribute that has one, by exact name.
    exact: {string: Rule}
    --- The prefix rules, longest prefix first.
    prefixes: {types.Prefix}
    --- The name families also read with a `data-` prefix.
    families: {string}
    --- Cache of rules returned by `classify`.
    known: mut {string: Rule}
    --- Cache of attributes for which `classify` returned nil.
    plain: mut {string: boolean}
  end

  --- The dialects available to `{{use name}}`, keyed by name.
  registry: {string: types.Def}

  --- Returns the rule table for the always-on dialect and `names` from `registry`, or nil and a failure if a name is
  --- unknown or two named dialects give one attribute different rules.
  resolve: function(names: {string}, registry: {string: types.Def}): (Table) | (nil, Failure)
end

local function classify(self: Dialect.Table, attr: string): Rule?
  local known = self.known[attr]
  if known ~= nil then
    return known
  elseif self.plain[attr] == true then
    return nil
  end
  local name = attr
  if attr:sub(1, 5) == "data-" then
    local rest = attr:sub(6)
    for _, family in ipairs(self.families) do
      if rest:sub(1, #family) == family then
        name = rest
        break
      end
    end
  end
  local rule = self.exact[name]
  if rule == nil then
    for _, entry in ipairs(self.prefixes) do
      if name:sub(1, #entry.prefix) == entry.prefix then
        rule = entry.rule
        break
      end
    end
  end
  if rule == nil then
    self.plain[attr] = true
  else
    self.known[attr] = rule
  end
  return rule
end

--- Returns `attr` without the `data-` prefix used in htmx `data-hx-x` attributes.
local function bare(attr: string): string
  if attr:sub(1, 8) == "data-hx-" then
    return attr:sub(6)
  end
  return attr
end

--- Attributes refused by the always-on dialect that another dialect may relax to the class listed here: JSON from
--- Html.json and triggers from Htmx.trigger cannot run.
local RELAXABLE <const>: {string: types.Class} = { ["hx-vals"] = "json", ["hx-headers"] = "json",
  ["hx-request"] = "json", ["hx-trigger"] = "trigger" }

--- Returns true if the always-on dialect refuses a slot in `attr`. Expects `attr` without a `data-` prefix (see
--- `bare`).
local function locked(attr: string): boolean
  local rule = base.exact[attr]
  if rule == nil then
    for _, entry in ipairs(base.prefixes) do
      if attr:sub(1, #entry.prefix) == entry.prefix then
        rule = entry.rule
        break
      end
    end
  end
  return rule ~= nil and rule.class == "refused"
end

--- Returns why dialect `def` cannot hold `rule` for attribute `attr`, or "". A dialect cannot remove always-on
--- refusals. Only attributes in `RELAXABLE` may take the class `RELAXABLE` names.
local function unlockable(def: types.Def): string
  local function bad(what: string): string
    return "dialect '" .. def.name .. "' gives " .. what .. ", which the always-on dialect refuses a slot in " ..
      "and no dialect may change"
  end
  for attr, rule in pairs(def.exact) do
    local name = bare(attr)
    if locked(name) and RELAXABLE[name] ~= rule.class and rule.class ~= "refused" then
      return bad("'" .. attr .. "' the class " .. rule.class)
    end
  end
  for _, entry in ipairs(def.prefixes) do
    -- A prefix at least as long as a refused prefix covers only names the refused prefix also covers, and the tie
    -- goes to the later dialect.
    for _, held in ipairs(base.prefixes) do
      if held.rule.class == "refused" and bare(entry.prefix):sub(1, #held.prefix) == held.prefix and
          entry.rule.class ~= "refused" then
        return bad("the prefix '" .. entry.prefix .. "' the class " .. entry.rule.class)
      end
    end
  end
  return ""
end

--- Returns true if `a` and `b` are the same rule.
local function same(a: Rule, b: Rule): boolean
  return a.class == b.class and a.why == b.why
end

--- Returns the rule table for the always-on dialect and `names` from `registry`, or nil and a failure if a name is
--- unknown or two named dialects give one attribute different rules. A named dialect may override the always-on one,
--- as `htmx` does for `hx-vals`. `names` lists the dialects a template uses in order, and `registry` maps each name
--- to its definition.
function Dialect.resolve(names: {string}, registry: {string: types.Def}): (Dialect.Table) | (nil, Failure)
  local defs: mut {types.Def} = { base }
  for _, name in ipairs(names) do
    local def = registry[name]
    if def == nil then
      return nil, Failure.new("unknown dialect '" .. name .. "'")
    end
    local bad = unlockable(def)
    if bad ~= "" then
      return nil, Failure.new(bad)
    end
    defs[#defs + 1] = def
  end
  local exact: mut {string: Rule} = {}
  local owner: mut {string: string} = {}
  local order: mut {types.Prefix: integer} = {}
  local prefixes: mut {types.Prefix} = {}
  local seen: mut {string: boolean} = {}
  local families: mut {string} = {}
  for at, def in ipairs(defs) do
    for attr, rule in pairs(def.exact) do
      -- The always-on dialect is the one a named dialect may override, so
      -- that `hx-vals` is refused until a template says `{{use htmx}}`.
      local prior = exact[attr]
      if prior ~= nil then
        local holder = assert(owner[attr], "a rule is set with its owner")
        if holder ~= base.name and not same(prior, rule) then
          return nil, Failure.new("dialects '" .. holder .. "' and '" .. def.name .. "' give '" .. attr .. "' different rules")
        end
      end
      exact[attr] = rule
      owner[attr] = def.name
    end
    for _, entry in ipairs(def.prefixes) do
      prefixes[#prefixes + 1] = entry
      order[entry] = at
    end
    for _, family in ipairs(def.families) do
      if seen[family] ~= true then
        seen[family] = true
        families[#families + 1] = family
      end
    end
  end
  table.sort(prefixes, function(a: types.Prefix, b: types.Prefix): boolean
    if #a.prefix ~= #b.prefix then
      return #a.prefix > #b.prefix
    end
    local rank_a = assert(order[a], "every prefix was ranked as it was gathered")
    local rank_b = assert(order[b], "every prefix was ranked as it was gathered")
    return rank_a > rank_b
  end)
  local merged: Dialect.Table = { classify = classify, exact = exact, prefixes = prefixes, families = families,
    known = {}, plain = {} }
  return merged
end

Dialect.registry = { htmx = htmx }

return Dialect
