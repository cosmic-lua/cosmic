--- Tests of [`internal.build.findings`]: a long report shows its first findings, counts the rest and keeps the whole.

local Fs = require("cosmic.fs")
local Findings = require("internal.build.findings")

--- `count` findings of `code` in `file`, each with the source line under it as a report shows it.
local function found(file: string, count: integer, code: string): string
  local lines: mut {string} = {}
  for i = 1, count do
    lines[#lines + 1] = file .. ":" .. tostring(i) .. ":3: `f (x)` is `number` (" .. code .. "): convert it"
    lines[#lines + 1] = "  " .. tostring(i) .. " | f (x)"
  end
  return table.concat(lines, "\n")
end

local function test_a_report_that_fits_is_printed_as_it_is_and_kept_nowhere(tmp: string)
  local at = tmp .. "/findings.txt"
  local text = found("a.tl", 3, "not_assignable")
  assert(Findings.text(text, at) == text)
  local shown = Findings.shown({ text, "check: would fix  b.tl" }, at)
  assert(shown.rest == nil and shown.sections[1] == text and shown.sections[2] == "check: would fix  b.tl")
  assert(Fs.status(at)!.exists == false)
end

local function test_a_long_report_shows_whole_findings_then_counts_the_rest_and_keeps_them_all(tmp: string)
  local at = tmp .. "/findings.txt"
  local text = found("a.tl", 300, "not_assignable") .. "\n" .. found("b.tl", 20, "nil_not_allowed")
  local said = Findings.text(text, at)
  assert(#said < Findings.most + 500, tostring(#said))
  local shown, last = said:match("^(.*)\n([^\n]*)$")
  assert(shown ~= nil and last ~= nil and text:sub(1, #shown + 1) == shown .. "\n")
  local _, kept = shown:gsub("not_assignable", "")
  assert(shown:sub(-#(" | f (x)")) == " | f (x)", shown:sub(-80))
  assert(last == tostring(320 - kept) .. " more findings not shown; by code: not_assignable " .. tostring(300 - kept) ..
      ", nil_not_allowed 20; by file: a.tl " .. tostring(300 - kept) .. ", b.tl 20; all of them are in " .. at, last)
  assert(Fs.read(at)! == text .. "\n")
end

local function test_each_kind_of_finding_keeps_its_first_ones(tmp: string)
  local diff = "check: FAIL  not laid out  long.tl\n" .. string.rep("-a line of it\n", 5000)
  local broken = "check: FAIL  doc.md:1:2: a link that does not resolve"
  local shown = Findings.shown({ diff, "check: FAIL  " .. found("a.tl", 200, "not_assignable"), broken }, tmp .. "/findings.txt")
  assert(#table.concat(shown.sections) <= Findings.most)
  assert(#shown.sections[1]! > 3000 and #shown.sections[2]! > 3000 and shown.sections[3] == broken)
  assert(shown.rest!:find("; by file: a.tl ", 1, true) ~= nil, shown.rest)
end

local function test_one_line_longer_than_the_room_is_cut_at_a_character(tmp: string)
  local said = Findings.text(string.rep("\u{e9}", Findings.most) .. "\nand another", tmp .. "/findings.txt")
  local shown = said:match("^[^\n]*")
  assert(shown ~= nil and #shown <= Findings.most and utf8.len(shown) ~= nil)
  assert(said:find("\n2 more lines not shown; all of them are in ", 1, true) ~= nil, said:sub(-200))
end

local function test_a_report_that_cannot_be_kept_says_why(tmp: string)
  local text = found("a.tl", 300, "not_assignable")
  local said = Findings.text(text, tmp .. "/none/findings.txt")
  assert(said:find("; they could not be kept: ", 1, true) ~= nil, said:sub(-300))
  local nowhere = Findings.text(text, "")
  assert(nowhere:match("[^\n]*$") == nowhere:match("[^\n]*; by file: a.tl %d+$"), nowhere:sub(-300))
end

--- Findings and the files a run changed are both left out, and each is counted.
local function test_lines_that_are_no_finding_are_counted_beside_the_findings(tmp: string)
  local shown = Findings.shown({ found("a.tl", 300, "not_assignable"), string.rep("fix: fixed  b.tl\n", 600) .. "fix: fixed  c.tl" },
    tmp .. "/findings.txt")
  local _, kept = shown.sections[2]!:gsub("fixed", "")
  assert(shown.rest!:find(" more findings and " .. tostring(601 - kept) .. " more lines not shown; ", 1, true) ~= nil, shown.rest)
end
