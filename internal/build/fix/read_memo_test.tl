--- A memo of what `cosmic fix` reads off a Teal file ([`internal.build.fix.read_memo`]) gives back what the read made: the
--- comment blocks, what each line of a block sees declared (its own names, the names every comment sees, its aliases),
--- the top-level names, the candidates and the plurals; and a text that is no memo of a read is a miss.
local Node = require("internal.build.syntax_node")
local ReadMemo = require("internal.build.fix.read_memo")
local SyntaxLinks = require("internal.build.syntax_links")
local Store = require("cosmic.store")
local Test = require("cosmic.test")

Test.policy{}

local source = table.concat({
  "local Fs = require(\"cosmic.fs\")",
  "",
  "--- A box: see [`Box.n`] and `Fs.read`.",
  "local record Box",
  "  n: integer",
  "end",
  "",
  "local function f(b: Box): integer",
  "  local inner = Fs",
  "  -- `inner` and [`b`] are in scope here.",
  "  return b.n + (inner and 0 or 1)",
  "end",
  "",
  "return { Box = Box, f = f }",
  "",
}, "\n")

local function sorted_keys(set: {string: boolean}): string
  local keys: mut {string} = {}
  for k in pairs(set) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  return table.concat(keys, ",")
end

local function test_a_read_comes_back_as_it_was_kept()
  local chunk = assert(Node.parse(source, "box.tl"))
  local settled = SyntaxLinks.settled(chunk, Node.scope(chunk, "box.tl"))
  local read: ReadMemo.Read = {
    settled = settled,
    candidates = { { source_symbol = "box.f", text = "f", line = 8, method = true }, { source_symbol = "box.g", text = "g", line = 9 } },
    plurals = { source = source, sites = { { "a", "b" }, { "c" } } },
    requires = { "cosmic.fs" },
    returns = { { "x", "1" } },
  }
  local back = assert(ReadMemo.decode(ReadMemo.encode(read), source))
  assert(#back.settled.blocks == #settled.blocks and #settled.blocks > 0)
  for i, block in ipairs(settled.blocks) do
    local other = assert(back.settled.blocks[i])
    assert(other.line == block.line and other.text == block.text, "block " .. tostring(i))
  end
  assert(sorted_keys(back.settled.module_level) == sorted_keys(settled.module_level))
  local facts, kept = SyntaxLinks.facts_of(settled, source), SyntaxLinks.facts_of(back.settled, source)
  for line in pairs(settled.lines) do
    local want, got = facts.known.at(line), kept.known.at(line)
    for _, name in ipairs({ "Box", "Fs", "f", "inner", "b", "Box.n", "nothing" }) do
      assert((want.names[name] == true) == (got.names[name] == true), name .. " on line " .. tostring(line))
    end
    assert(want.aliases["Fs"] == got.aliases["Fs"], "the alias of Fs on line " .. tostring(line))
    assert(want.aliases["inner"] == got.aliases["inner"], "the alias of inner on line " .. tostring(line))
  end
  local candidates = assert(back.candidates)
  assert(#candidates == 2 and assert(candidates[1]).method == true and assert(candidates[2]).method == nil)
  assert(assert(candidates[2]).line == 9 and assert(candidates[1]).source_symbol == "box.f")
  local plurals = assert(back.plurals)
  assert(plurals.source == source and #plurals.sites == 2 and assert(plurals.sites[1])[2] == "b")
  assert(assert(back.requires)[1] == "cosmic.fs" and assert(assert(back.returns)[1])[2] == "1")
end

local function test_what_a_read_left_out_stays_out_and_another_text_is_a_miss()
  local chunk = assert(Node.parse(source, "box.tl"))
  local read: ReadMemo.Read = { settled = SyntaxLinks.settled(chunk, Node.scope(chunk, "box.tl")) }
  local back = assert(ReadMemo.decode(ReadMemo.encode(read), source))
  assert(back.candidates == nil and back.plurals == nil and back.requires == nil and back.returns == nil)
  assert(ReadMemo.decode("", source) == nil)
  assert(ReadMemo.decode("other 1\n", source) == nil)
end

--- A light decode gives the candidates, plurals and requires but none of what the links read, and decodes none of it:
--- a block's text that a decode would refuse is not met.
local function test_a_light_decode_leaves_out_what_the_links_read()
  local chunk = assert(Node.parse(source, "box.tl"))
  local read: ReadMemo.Read = {
    settled = SyntaxLinks.settled(chunk, Node.scope(chunk, "box.tl")),
    candidates = { { source_symbol = "box.f", text = "f", line = 8 } },
    plurals = { source = source, sites = { { "a", "b" } } },
    requires = { "cosmic.fs" },
  }
  local text = ReadMemo.encode(read)
  local light = assert(ReadMemo.decode(text, source, true))
  assert(#light.settled.blocks == 0 and next(light.settled.lines) == nil and next(light.settled.module_level) == nil)
  assert(assert(light.candidates)[1] ~= nil and assert(light.plurals).sites[1] ~= nil)
  assert(assert(light.requires)[1] == "cosmic.fs")
  assert(#assert(ReadMemo.decode(text, source)).settled.blocks > 0)
  -- What follows the links' row is never read by a light decode.
  assert(ReadMemo.decode(text .. "\nblock\tnot a line", source) == nil)
  assert(ReadMemo.decode(text .. "\nblock\tnot a line", source, true) ~= nil)
  -- A text without the row is no memo a light decode knows.
  assert(ReadMemo.decode("read 2\ncompared", source, true) == nil)
end

--- A read's salt is the code a read runs: what [`internal.build.fix.read`] loads, however far, holds none of the rest of fix or of
--- the tree checks, so an edit there leaves every read kept.
local function test_the_code_a_read_runs_holds_no_other_part_of_fix_or_the_tree_checks()
  local seen: mut {string: boolean} = {}
  local stack: mut {string} = { "internal.build.fix.read" }
  while #stack > 0 do
    local name = assert(table.remove(stack))
    if not (seen[name] == true) then
      seen[name] = true
      local needs = assert(Store.requires(name))
      for _, need in ipairs(needs) do
        stack[#stack + 1] = need
      end
    end
  end
  local allowed: {string: boolean} = { ["internal.build.fix.read"] = true, ["internal.build.fix.read_memo"] = true,
    ["internal.build.fix.near"] = true, ["internal.build.tree_checks.known"] = true, ["internal.build.tree_checks.common"] = true }
  for name in pairs(seen) do
    local part = name == "internal.build.fix" or name:sub(1, 19) == "internal.build.fix." or name == "internal.build.tree_checks" or
      name:sub(1, 27) == "internal.build.tree_checks."
    assert(not part or allowed[name] == true, name .. " is in the code a read runs")
  end
end
