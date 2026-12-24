--- Fuzz properties for [`Merge.three`]: a side that changes nothing gives way to the other, two equal sides are the
--- result, the sides may change places, and an edit that both sides make is made once or is a conflict, whatever else one
--- of them changes.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Array = require("cosmic.array")
local Fuzz = require("cosmic.fuzz")
local Merge = require("cosmic.merge")
local Test = require("cosmic.test")

Test.policy{}

local LINES <const> = { "a\n", "b\n", "c\n", "d\n" }

local function gen_lines(src: Fuzz.Source, max: integer): {string}
  local lines: mut {string} = {}
  while Fuzz.more(src, #lines, max) do
    lines[#lines + 1] = Fuzz.pick(src, LINES)
  end
  return lines
end

--- `lines` with a few of them left out, changed or added to, and now and then no line end at the end.
local function edited(src: Fuzz.Source, lines: {string}): string
  local out: mut {string} = {}
  for _, line in ipairs(lines) do
    local how = src:int(0, 11)
    if how ~= 1 then out[#out + 1] = if how == 2 then Fuzz.pick(src, LINES) else line end end
    if how == 3 then out[#out + 1] = Fuzz.pick(src, LINES) end
  end
  local text = table.concat(out)
  return if src:int(0, 5) == 1 then (text:gsub("\n$", "")) else text end
end

local function gen_sides(src: Fuzz.Source): string
  local base = gen_lines(src, 12)
  return Fuzz.pack({ if src:int(0, 5) == 1 then (table.concat(base):gsub("\n$", "")) else table.concat(base) end, edited(src, base), edited(src, base) })
end

local function fuzz_a_merge_holds_to_its_laws(): Fuzz.Target
  return Fuzz.target({
    name = "merge laws",
    gen = gen_sides,
    requires = { "clean", "conflict" },
    check = function(input: string): boolean, string
      local sides = Fuzz.unpack(input)
      local base, ours, theirs = Array.at(sides, 1), Array.at(sides, 2), Array.at(sides, 3)
      if Merge.three(base, base, theirs).text ~= theirs then
        return false, "ours unchanged does not give theirs"
      end
      if Merge.three(base, ours, base).text ~= ours then
        return false, "theirs unchanged does not give ours"
      end
      if Merge.three(base, ours, ours).text ~= ours then
        return false, "the same change twice is not made once"
      end
      local one, other = Merge.three(base, ours, theirs), Merge.three(base, theirs, ours)
      if one.conflicts ~= other.conflicts then
        return false, ("%d conflicts, and %d with the sides changed"):format(one.conflicts, other.conflicts)
      end
      if one.conflicts == 0 and one.text ~= other.text then
        return false, ("%q, and %q with the sides changed"):format(one.text, other.text)
      end
      Fuzz.label(if one.conflicts == 0 then "clean" else "conflict" end)
      return true, ""
    end,
  })
end

--- A base of two parts, which share no line and have one between them, an edit of both parts, and the same edit of the
--- second part alone.
local function gen_shared(src: Fuzz.Source): string
  local head, tail = gen_lines(src, 6), gen_lines(src, 6)
  local head_after, tail_after = edited(src, head):upper(), edited(src, tail)
  local head_before = table.concat(head):upper()
  local middle = "=\n"
  if head_after:sub(-1) ~= "\n" and head_after ~= "" then middle = "\n=\n" end
  return Fuzz.pack({ head_before .. "=\n" .. table.concat(tail), head_after .. middle .. tail_after,
    head_before .. "=\n" .. tail_after })
end

local function fuzz_an_edit_of_both_sides_is_made_once_or_a_conflict(): Fuzz.Target
  return Fuzz.target({
    name = "merge shared edit",
    gen = gen_shared,
    requires = { "both edit" },
    shares = { clean = 0.5 },
    check = function(input: string): boolean, string
      local sides = Fuzz.unpack(input)
      local base, ours, theirs = Array.at(sides, 1), Array.at(sides, 2), Array.at(sides, 3)
      if theirs ~= base and ours ~= theirs then Fuzz.label("both edit") end
      for _, merged in ipairs({ Merge.three(base, ours, theirs), Merge.three(base, theirs, ours) }) do
        if merged.conflicts == 0 then Fuzz.label("clean") end
        if merged.conflicts == 0 and merged.text ~= ours then
          return false, ("%q and %q, of %q, merge to %q"):format(ours, theirs, base, merged.text)
        end
      end
      return true, ""
    end,
  })
end
