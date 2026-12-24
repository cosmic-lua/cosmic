--- What a run prints of the findings it fails for, bounded. A wrong change of the checker refuses most of the tree, and
--- a report of every finding is hundreds of kilobytes, which buries what went wrong and fills an agent's context. So a
--- report longer than [`Findings.most`] shows the first of its findings, each whole, then says how many it left out,
--- of what codes and in what files, and names the file of the build directory ([`internal.build.paths`]' `findings`) that holds
--- them all.

local Fs = require("cosmic.fs")
local TerminalText = require("internal.build.terminal_text")
local plural = require("internal.build.plural")

local record Findings
  --- A report cut to what a run prints.
  record Shown
    --- What to print of each section given, in their order: "" where nothing of it fits.
    sections: {string}
    --- The line that says what was left out and where all of it is; nil where nothing was.
    rest?: string
  end

  --- The most bytes a report prints of its findings, the line that says what was left out apart.
  most: integer
end

Findings.most = 8000

--- How many codes, and how many files, the line of what was left out names before it counts the rest.
local named_most <const> = 5

--- What ends the line over the findings of a file the build refused.
local heading <const> = ": the compiler refused it"

--- Where a finding begins, as a line of a report says it.
local record Beginning
  --- The file it is in, "" where the line names none.
  file: string
  --- Its code, "" where it has none.
  code: string
end

--- The finding that begins at `line`; nil where none does: a source line shown under one, a line of a diff, the heading
--- over a file's findings.
local function beginning(line: string): Beginning?
  local bare = line:gsub("^%l+: FAIL  ", "")
  local file, said = bare:match("^([^:%s]+):%d+:%d+: (.*)$")
  if file ~= nil and said ~= nil then
    return { file = file, code = said:match(" %((%l[%l%d_]*)%): ") or "" }
  end
  if bare == line or bare:sub(-#heading) == heading then return nil end
  return { file = bare:match("^not laid out  (%S+)$") or bare:match("^([^:%s]+): ") or "", code = "" }
end

--- `counts` as "nil_not_allowed 12, not_assignable 3, and 2 more", the largest first, or "" where it holds none.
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

--- How many bytes of `text` to print where `most` is all there is room for: up to the last finding that begins within it, so
--- that each one shown is whole; where the first finding alone is longer, up to its last whole line; and where that line
--- is, up to a whole character.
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

--- The room each of `sections` has of [`Findings.most`]: a section that needs less than an even share leaves the rest of it
--- to the others, so the first findings of each are shown however long another is.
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

--- What to print of the report made of `sections`, each the findings of one kind as lines, and of `path`, where the whole of a
--- report too long to print is written: "" where there is no build directory.
function Findings.shown(sections: {string}, path: string): Findings.Shown
  local room = rooms(sections)
  local shown: mut {string} = {}
  local codes: mut {string: integer} = {}
  local files: mut {string: integer} = {}
  -- Lines are counted where no finding was left out of a section: the files a run changed, or the end of one long finding.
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

--- [`Findings.shown`] of a report of one kind, as one text.
function Findings.text(text: string, path: string): string
  local shown = Findings.shown({ text }, path)
  local rest = shown.rest
  return if rest == nil then text else shown.sections[1]! .. "\n" .. rest end
end

return Findings
