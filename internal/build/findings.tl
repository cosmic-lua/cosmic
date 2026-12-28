--- Bounds the findings printed when a run fails. A bad checker change can fail most of the tree, producing hundreds
--- of kilobytes of output that bury the cause and fill an agent's context. When a report exceeds [`Findings.most`]
--- bytes, it prints the first whole findings, summarizes how many were omitted (with their codes and files), and
--- names the file in the build directory ([`internal.build.paths`]' `findings`) that holds all of them.

local Fs = require("cosmic.fs")
local TerminalText = require("cosmic.terminal_text")
local plural = require("lang.plural")

local record Findings
  --- A report cut to what a run prints.
  record Shown
    --- The text to print for each given section, in order, or "" if none of a section fits.
    sections: {string}
    --- Summary line stating what was omitted and where the full report is stored, or nil if nothing was omitted.
    rest?: string
  end

  --- The maximum number of bytes a report prints for its findings, excluding the summary line of omitted findings.
  most: integer
end

Findings.most = 8000

--- Maximum number of codes and files named in the omitted-findings summary line before counting the rest.
local named_most <const> = 5

--- Suffix of the heading line above a refused file's findings.
local heading <const> = ": the compiler refused it"

--- The start of a finding, parsed from a report line.
local record Beginning
  --- The file containing the finding, or "" if the line names none.
  file: string
  --- The finding's code, or "" if it has none.
  code: string
end

--- Returns the finding that starts at `line`, or nil if `line` does not start a finding (such as a source line under
--- a finding, a diff line, or a file heading).
local function beginning(line: string): Beginning?
  local bare = line:gsub("^%l+: FAIL  ", "")
  local file, said = bare:match("^([^:%s]+):%d+:%d+: (.*)$")
  if file ~= nil and said ~= nil then
    return { file = file, code = said:match(" %((%l[%l%d_]*)%): ") or "" }
  end
  if bare == line or bare:sub(-#heading) == heading then return nil end
  return { file = bare:match("^not laid out  (%S+)$") or bare:match("^([^:%s]+): ") or "", code = "" }
end

--- Returns `counts` formatted as "nil_not_allowed 12, not_assignable 3, and 2 more", largest first, or "" if it is
--- empty.
local function ranked(counts: {string: integer}): string
  local names: mut {string} = {}
  for name in pairs(counts) do
    names[#names + 1] = name
  end
  table.sort(names, function(a: string, b: string): boolean
    local x, y = counts[a] or 0, counts[b] or 0
    if x ~= y then return x > y end
    return a < b
  end)
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    if #out == named_most then break end
    out[#out + 1] = name .. " " .. tostring(counts[name] or 0)
  end
  if #names > named_most then out[#out + 1] = "and " .. tostring(#names - named_most) .. " more" end
  return table.concat(out, ", ")
end

--- Returns the number of bytes of `text` to print within `most` bytes: up to the last finding that begins within
--- `most` bytes so each finding shown is whole. If the first finding alone is longer, cuts at its last whole line. If
--- that line is longer, cuts at a whole character.
local function cut_at(text: string, most: integer): integer
  if #text <= most then return #text end
  local finding, line_end, at = 0, 0, 1
  local headed = false
  while at <= most + 1 do
    local stop = text:find("\n", at, true) or (#text + 1)
    if at > 1 then
      line_end = at - 1
    end
    -- A file's heading goes with the first finding under it.
    local line = text:sub(at, stop - 1)
    local heads = line:sub(-#heading) == heading
    if at > 1 and (heads or (not headed and beginning(line) ~= nil)) then finding = at - 1 end
    headed = heads
    at = stop + 1
  end
  if finding > 0 then return finding end
  if line_end > 0 then return line_end end
  local cut = most
  while cut > 0 and ((text:byte(cut + 1) or 0) & 0xC0) == 0x80 do
    cut = cut - 1
  end
  return cut
end

--- Returns the byte limit for each section in `sections` out of [`Findings.most`]. A section that needs less than an
--- even share leaves the remainder to the other sections, so the first findings of each section are shown however
--- long another section is.
local function rooms(sections: {string}): {integer}
  local order: mut {integer} = {}
  for i in ipairs(sections) do
    order[#order + 1] = i
  end
  table.sort(order, function(a: integer, b: integer): boolean
    local x, y = #sections[a]!, #sections[b]!
    if x ~= y then return x < y end
    return a < b
  end)
  local out: mut {integer} = {}
  for _ in ipairs(sections) do
    out[#out + 1] = 0
  end
  local left = Findings.most
  for n, i in ipairs(order) do
    local room = math.min(#sections[i]!, left // (#order - n + 1))
    if out[i] ~= nil then out[i] = room end
    left = left - room
  end
  return out
end

--- Returns the printable part of a report made of `sections`, each holding the findings of one kind as lines. `path`
--- is where the full report is written if it is too long to print, or "" if there is no build directory.
function Findings.shown(sections: {string}, path: string): Findings.Shown
  local room = rooms(sections)
  local shown: mut {string} = {}
  local codes: mut {string: integer} = {}
  local files: mut {string: integer} = {}
  -- Lines are counted when no finding was left out of a section: the files a run changed, or the end of one long
  -- finding.
  local findings, lines = 0, 0
  for i, text in ipairs(sections) do
    local cut = cut_at(text, room[i]!)
    shown[#shown + 1] = (text:sub(1, cut):gsub("\n$", ""))
    if cut < #text then
      local found, passed = 0, 0
      for line in (text:sub(cut + 1) .. "\n"):gmatch("([^\n]*)\n") do
        passed = passed + 1
        local begun = beginning(line)
        if begun ~= nil then
          local file, code = begun.file, begun.code
          found = found + 1
          if file ~= "" then files[file] = (files[file] or 0) + 1 end
          if code ~= "" then codes[code] = (codes[code] or 0) + 1 end
        end
      end
      findings = findings + found
      if found == 0 then lines = lines + passed end
    end
  end
  if findings + lines == 0 then return { sections = shown, rest = nil } end
  local rest = (if findings == 0 then "" else plural.count(findings, "more finding") end) ..
    (if findings > 0 and lines > 0 then " and " else "" end) ..
    (if lines == 0 then "" else plural.count(lines, "more line") end) .. " not shown"
  local by_code, by_file = ranked(codes), ranked(files)
  if by_code ~= "" then rest = rest .. "; by code: " .. by_code end
  if by_file ~= "" then rest = rest .. "; by file: " .. by_file end
  if path == "" then return { sections = shown, rest = rest } end
  local wrote, why = Fs.write(path, TerminalText.lines(table.concat(sections, "\n")) .. "\n")
  return { sections = shown,
    rest = rest .. (if wrote then "; all of them are in " .. path else "; they could not be kept: " .. tostring(why) end) }
end

--- Returns [`Findings.shown`] for a report of one kind as one string.
function Findings.text(text: string, path: string): string
  local shown = Findings.shown({ text }, path)
  local rest = shown.rest
  return if rest == nil then text else shown.sections[1]! .. "\n" .. rest end
end

return Findings
