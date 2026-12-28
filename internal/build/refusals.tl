--- The refusals of a compile ([`importer.Result`]'s `refused`) as a run that fails for them shows them: the
--- diagnostics of the files refused for what they hold first, each whole, then the files left out only for requiring one
--- of those in a line of their own, then how many of each. One refused module that many files require would otherwise
--- bury its diagnostic among their lines, in the order they compiled.
---
--- A file that requires a refused module is checked all the same where that is sound ([`internal.build.importer`] says when). One with
--- findings of its own is refused for what it holds, and its line is its diagnostic. One with none has the line of a file
--- left out, which says that it was checked.

local AnalysisSchema = require("internal.build.analysis_schema")
local Findings = require("internal.build.findings")
local identity = require("internal.build.identity")

local record refusals
  --- The refusals a run shows, sorted out ([`refusals.cascade`]).
  record Cascade
    --- The refusals of the files refused for what they hold, each whole, in the order of the compile.
    roots: {string}
    --- The files left out only for requiring a refused module, in the order of the compile.
    dependents: {string}
    --- How many of `dependents` were checked all the same, and have no finding of their own.
    checked: integer
    --- How many files `roots` refuse.
    own: integer
  end

  --- A text of refusals in its parts ([`refusals.parted`]).
  record Parted
    --- The refusals of the files refused for what they hold.
    roots: string
    --- The line of the dependents, and the count; "" where it has none.
    closing: string
  end
end

--- How many file names the line of the dependents names before it counts the rest.
local named_most <const> = 10

--- What ends the line [`internal.build.importer`] writes for a file left out only for requiring a refused module, where it checked
--- the file all the same against the declarations of what it requires and found nothing: the file builds once the modules
--- it requires do. A line without it is of a file not checked (a module it requires does not parse, or its declarations
--- do not stand, so nothing sound can be said of the file), which may have findings yet.
local checked_clean <const> = "; checked all the same, it has no finding of its own"

--- The file a refusal line is of: what comes before its first colon.
local function file_of(line: string): string
  return line:match("^([^:\n]+)") or line
end

--- Sorts the refusals `lines` of a compile by the positions `roots` gives each file ([`importer.Result`]'s
--- `refusal_roots`): a line at a position some file is held out by is a root, and any other line is a file that requires
--- a refused module. Where `chosen` is given, only the lines at its positions are shown, and the roots those rest on: a
--- file refused for what it holds may rest on the refusal of a module it requires too.
--- Where `roots` gives nothing, as a result from before it did, every line is a root.
function refusals.cascade(lines: {string}, roots: {string:{integer}}, chosen?: {integer:boolean}): refusals.Cascade
  local is_root: mut {integer:boolean} = {}
  local any = false
  for _, positions in pairs(roots) do
    for _, position in ipairs(positions) do
      is_root[position] = true
      any = true
    end
  end
  local shown: mut {integer:boolean} = {}
  local dependents: mut {string} = {}
  local checked = 0
  for position, line in ipairs(lines) do
    if chosen == nil or chosen[position] == true then
      if is_root[position] == true or not any then
        shown[position] = true
      else
        dependents[#dependents + 1] = file_of(line)
        if line:sub(-#checked_clean) == checked_clean then
          checked = checked + 1
        end
      end
      if any then
        for _, root in ipairs(roots[file_of(line)] or {}) do
          shown[root] = true
        end
      end
    end
  end
  local out: mut {string} = {}
  local leaning: mut {string:boolean} = {}
  local files: mut {string:boolean} = {}
  local own = 0
  for position, line in ipairs(lines) do
    if is_root[position] ~= true then leaning[file_of(line)] = true end
    if shown[position] == true then
      out[#out + 1] = line
      if not any and files[file_of(line)] ~= true then
        files[file_of(line)] = true
        own = own + 1
      end
    end
  end
  -- One refusal may hold out several files (sources alike are one), each refused on its own.
  for file, positions in pairs(roots) do
    if leaning[file] ~= true then
      local held = false
      for _, position in ipairs(positions) do
        if shown[position] == true then held = true end
      end
      if held then own = own + 1 end
    end
  end
  return { roots = out, dependents = dependents, checked = checked, own = own }
end

--- What begins the line of the dependents ([`refusals.collapsed`]).
local collapsed_start <const> = "not compiled, since each requires a refused module"

--- The line that names the files `cascade` left out only for requiring a refused module, or nil where there are none.
function refusals.collapsed(cascade: refusals.Cascade): string?
  local dependents = cascade.dependents
  if #dependents == 0 then return nil end
  local named: mut {string} = {}
  for _, file in ipairs(dependents) do
    if #named == named_most then break end
    named[#named + 1] = file
  end
  local more = #dependents - #named
  local checked = cascade.checked
  local findings = "; their own findings show once the files above build"
  if checked == #dependents then
    findings = if checked == 1 then "; it was checked all the same, and has no finding of its own" else
      "; each was checked all the same, and has no finding of its own" end
  elseif checked > 0 then
    findings = "; " .. tostring(checked) .. " of them " .. (if checked == 1 then "was" else "were" end) ..
      " checked all the same, with no finding of " .. (if checked == 1 then "its" else "their" end) ..
      " own, and the findings of the rest show once the files above build"
  end
  return collapsed_start .. ", directly or through another: " .. table.concat(named, ", ") ..
    (if more > 0 then ", and " .. tostring(more) .. " more" else "" end) .. findings
end

--- How many files `cascade` refused for what they hold, and how many it left out for requiring one: "2 files refused on
--- their own, 5 not compiled because they require one". Nil where none was left out, when the roots are all there is.
function refusals.counted(cascade: refusals.Cascade): string?
  local left = #cascade.dependents
  if left == 0 then return nil end
  local own = cascade.own
  return tostring(own) .. (if own == 1 then " file refused on its own, " else " files refused on their own, " end) ..
    tostring(left) .. (if left == 1 then " not compiled because it requires one" else
      " not compiled because they require one" end)
end

--- The refusals `lines` of a compile, with the positions `roots` ([`refusals.cascade`]), as one text: the roots, the
--- line of the dependents and the count, a line apart. Given `path`, the roots are as [`Findings.text`] prints them, all of
--- them in that file where they are too long: for a text a run prints as it is, not one it reads the refusals of.
function refusals.text(lines: {string}, roots: {string:{integer}}, path?: string): string
  local cascade = refusals.cascade(lines, roots)
  local out: mut {string} = {}
  if #cascade.roots > 0 then
    local told = table.concat(cascade.roots, "\n")
    out[1] = if path == nil then told else Findings.text(told, path) end
  end
  local collapsed, counted = refusals.collapsed(cascade), refusals.counted(cascade)
  if collapsed ~= nil then out[#out + 1] = collapsed end
  if counted ~= nil then out[#out + 1] = counted end
  return table.concat(out, "\n")
end

--- The parts of `text`, which [`refusals.text`] wrote.
function refusals.parted(text: string): refusals.Parted
  local at = text:find("\n" .. collapsed_start, 1, true)
  if at == nil then return { roots = text, closing = "" } end
  return { roots = text:sub(1, at - 1), closing = text:sub(at + 1) }
end

--- `text`, which [`refusals.text`] wrote whole, as it writes it where it is given `path`.
function refusals.bounded(text: string, path: string): string
  local parts = refusals.parted(text)
  return Findings.text(parts.roots, path) .. (if parts.closing == "" then "" else "\n" .. parts.closing end)
end

--- Whether `file` is a test or test support, which a tool carries none of and no module it carries may require
--- ([`internal.build.positions`]). By its path alone ([`analysis_schema.kind_of`]): a guide under `doc/guides/` is of the test
--- kind in `inputs`, but the tool carries its prose, so it is not one here.
local function test_side(file: string): boolean
  return AnalysisSchema.kind_of(file) == "test" or AnalysisSchema.is_support(file)
end

--- Whether `file` is one the tool carries none of: a test or test support ([`test_side`]), or a file apart from the tool
--- ([`identity.apart_from_tool`]: a scratch script at the root, another app under `cmd/`).
local function uncarried(file: string): boolean
  return test_side(file) or identity.apart_from_tool(file)
end

--- Whether every refusal of `lines`, and every file `roots` holds out ([`importer.Result`]'s `refusal_roots`), is of a
--- file the tool carries none of ([`uncarried`]): the modules a tool carries all built, since one that required a refused
--- file would be refused too, so a tool written from them is whole, and the run that names a refused file says why it
--- fails. False where there is no refusal, or `roots` is nil, as a result from before it was kept.
function refusals.uncarried_only(lines: {string}, roots?: {string:{integer}}): boolean
  if #lines == 0 or roots == nil then return false end
  for _, line in ipairs(lines) do
    if not uncarried(file_of(line)) then return false end
  end
  for file in pairs(roots) do
    if not uncarried(file) then return false end
  end
  return true
end

--- Whether a boot that refused `lines` writes the tool all the same: where all are of files the tool carries none of
--- ([`refusals.uncarried_only`]), but not where `whole`, COSMIC_BOOT_WHOLE's value, is "1". CI sets that: each of its
--- jobs boots first, so one whose tree holds a refused file ends there, in minutes, rather than after a suite that
--- cannot pass.
function refusals.boot_goes_on(lines: {string}, roots?: {string:{integer}}, whole?: string): boolean
  return whole ~= "1" and refusals.uncarried_only(lines, roots)
end

--- Whether every refusal of `lines`, and every file `roots` holds out, is of a file apart from the tool
--- ([`identity.apart_from_tool`]: a scratch script at the root, another app under `cmd/`), which no module of the tree
--- but another such file may require: the rest of the tree built, and a projection written from it is whole but for
--- them. Narrower than [`refusals.uncarried_only`], for a test the tree runs is no file apart from it. False where there
--- is no refusal, or `roots` is nil.
function refusals.apart_only(lines: {string}, roots?: {string:{integer}}): boolean
  if #lines == 0 or roots == nil then return false end
  for _, line in ipairs(lines) do
    if not identity.apart_from_tool(file_of(line)) then return false end
  end
  for file in pairs(roots) do
    if not identity.apart_from_tool(file) then return false end
  end
  return true
end

--- What a boot says after [`refusals.text`] where it writes the tool all the same ([`refusals.uncarried_only`]).
function refusals.written_without_uncarried(): string
  return "only files the tool does not carry (tests, test support, files at the root, apps under cmd/ except " ..
    "cmd/cosmic/) are refused, so the tool is written; running them fails until they build"
end

return refusals
