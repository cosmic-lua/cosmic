--- Formats compile refusals ([`importer.Result`]'s `refused`) for a failing run. Lists the full diagnostics of files
--- refused for their own errors first, then a single line listing files skipped only because they require a refused
--- module, then the count of each. Without this grouping, a refused module required by many files would have its
--- diagnostic buried among their lines in compile order.
---
--- A file that requires a refused module is still checked when that is sound ([`internal.build.importer`] says when).
--- A file with findings of its own is refused for its own errors, and its line holds its diagnostic. A file with no
--- findings of its own is listed as skipped, with a note that it was checked.

local AnalysisSchema = require("lang.analysis_schema")
local Findings = require("internal.build.findings")
local identity = require("internal.build.identity")

local record refusals
  --- Compile refusals grouped for display ([`refusals.cascade`]).
  record Cascade
    --- Full diagnostics of files refused for their own errors, in compile order.
    roots: {string}
    --- Files skipped only because they require a refused module, in compile order.
    dependents: {string}
    --- Number of `dependents` that were still checked and had no findings of their own.
    checked: integer
    --- Number of files refused by `roots`.
    own: integer
  end

  --- Formatted refusal text split into its parts ([`refusals.parted`]).
  record Parted
    --- Diagnostics of files refused for their own errors.
    roots: string
    --- The dependents line and the count line, or "" if there are no dependents.
    closing: string
  end
end

--- Maximum number of file names listed on the dependents line before summarizing the rest as a count.
local named_most <const> = 10

--- Suffix that [`internal.build.importer`] appends to a skipped dependent's line when it still checked the file
--- against its imports' declarations and found no errors. That file builds once the modules it requires do. A line
--- without this suffix is for an unchecked file (an imported module does not parse or its declarations are invalid,
--- so no sound check is possible), which may still have findings.
local checked_clean <const> = "; checked all the same, it has no finding of its own"

--- Returns the file path of a refusal line: the text before its first colon.
local function file_of(line: string): string
  return line:match("^([^:\n]+)") or line
end

--- Groups compile refusal `lines` using the root positions `roots` records for each file ([`importer.Result`]'s
--- `refusal_roots`). A line at a position referenced by `roots` is a root refusal; any other line is a file skipped
--- because it requires a refused module. If `chosen` is given, includes only the lines at its positions and the roots
--- they depend on (a file refused for its own errors may also depend on a refused import). If `roots` is empty,
--- treats every line as a root.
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
  -- One refusal can cover several files with identical source, each refused on its own.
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

--- Prefix of the dependents line ([`refusals.collapsed`]).
local collapsed_start <const> = "not compiled, since each requires a refused module"

--- Returns the line listing files that `cascade` skipped only because they require a refused module, or nil if there
--- are none.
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

--- Returns a summary line of how many files `cascade` refused for their own errors and how many it skipped for
--- requiring a refused module, such as "2 files refused on their own, 5 not compiled because they require one".
--- Returns nil if no files were skipped.
function refusals.counted(cascade: refusals.Cascade): string?
  local left = #cascade.dependents
  if left == 0 then return nil end
  local own = cascade.own
  return tostring(own) .. (if own == 1 then " file refused on its own, " else " files refused on their own, " end) ..
    tostring(left) .. (if left == 1 then " not compiled because it requires one" else
      " not compiled because they require one" end)
end

--- Returns the compile refusals `lines` grouped by `roots` ([`refusals.cascade`]) as a single text: the root
--- diagnostics, the dependents line, and the count line, each separated by a newline. If `path` is given, formats the
--- root diagnostics with [`Findings.text`], writing the full text to `path` if it is too long. Use `path` when
--- printing the text directly, not when parsing the refusals back out.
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

--- Splits `text` produced by [`refusals.text`] into its root and closing parts.
function refusals.parted(text: string): refusals.Parted
  local at = text:find("\n" .. collapsed_start, 1, true)
  if at == nil then return { roots = text, closing = "" } end
  return { roots = text:sub(1, at - 1), closing = text:sub(at + 1) }
end

--- Formats whole `text` produced by [`refusals.text`] the same way [`refusals.text`] formats it when given `path`.
function refusals.bounded(text: string, path: string): string
  local parts = refusals.parted(text)
  return Findings.text(parts.roots, path) .. (if parts.closing == "" then "" else "\n" .. parts.closing end)
end

--- Returns true if `file` is a test or test support file, which the tool does not carry and no carried module may
--- require ([`lang.positions`]). Decides by path alone ([`analysis_schema.kind_of`]): a guide under `doc/guides/` has
--- the test kind in `inputs`, but the tool carries its prose, so it returns false here.
local function test_side(file: string): boolean
  return AnalysisSchema.kind_of(file) == "test" or AnalysisSchema.is_support(file)
end

--- Returns true if the tool does not carry `file`: either a test or test support file ([`test_side`]), or a file
--- outside the tool ([`identity.apart_from_tool`], such as a scratch script at the root or another app under `cmd/`).
local function uncarried(file: string): boolean
  return test_side(file) or identity.apart_from_tool(file)
end

--- Returns true if every refusal in `lines` and every file in `roots` (`refusal_roots` of [`importer.Result`]) is a
--- file the tool does not carry ([`uncarried`]). When true, every module the tool carries built, because a module
--- requiring a refused file would be refused too. A tool written from them is whole, and a run that names a refused
--- file says why it fails. Returns false if there is no refusal or `roots` is nil, as in a result from before
--- `refusal_roots` was kept.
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

--- Returns true if a boot that refused `lines` still writes the tool: all refusals are in files the tool does not
--- carry ([`refusals.uncarried_only`]), and `whole` (the value of COSMIC_BOOT_WHOLE) is not "1". CI sets
--- COSMIC_BOOT_WHOLE to "1". Each CI job boots first, so a job whose tree holds a refused file ends there, in
--- minutes, rather than after a suite that cannot pass.
function refusals.boot_goes_on(lines: {string}, roots?: {string:{integer}}, whole?: string): boolean
  return whole ~= "1" and refusals.uncarried_only(lines, roots)
end

--- Returns true if every refusal in `lines` and every file in `roots` is a file apart from the tool
--- ([`identity.apart_from_tool`]: a scratch script at the root or another app under `cmd/`). No module in the tree
--- except another such file may require them; the rest of the tree built, and a projection written from it is whole
--- except for those files. This is narrower than [`refusals.uncarried_only`], because a test the tree runs is not a
--- file apart from the tool. Returns false if there is no refusal or `roots` is nil.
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

--- Returns the message a boot prints after [`refusals.text`] when it still writes the tool
--- ([`refusals.uncarried_only`]).
function refusals.written_without_uncarried(): string
  return "only files the tool does not carry (tests, test support, files at the root, apps under cmd/ except " ..
    "cmd/cosmic/) are refused, so the tool is written; running them fails until they build"
end

return refusals
