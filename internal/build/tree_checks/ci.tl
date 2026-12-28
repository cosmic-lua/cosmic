--- The checks of the tree over `internal/ci/`: every file of `internal/ci/testdata` type-checking standalone, and every module of the
--- CI driver requiring only `cmd.ci.*`, `internal.ci.*` and `cosmic.*`.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")
local SourceParse = require("internal.build.source_parse")
local identity = require("internal.build.identity")
local tree_common = require("internal.build.tree_checks.common")
local Pipeline = require("internal.build.pipeline")
local Ceilings = require("internal.build.ceilings")
local _ = require("internal.build.reads.all")
local record tree_ci
end

--- A Teal file under `internal/ci/testdata`: its path there, and its text or why it could not be read.
local record Testdata
  name: string
  text?: string
  trouble: string
end

--- The Teal files under `internal/ci/testdata` of the tree at `root`, in the order of their paths.
function tree_ci.testdata_of(root: string): {Testdata}
  local listed, _ = Fs.walk(root .. "/internal/ci/testdata")
  local names: mut {string} = {}
  for _, name in ipairs(listed or {}) do
    if name:match("%.tl$") then names[#names + 1] = name end
  end
  table.sort(names)
  local out: mut {Testdata} = {}
  for _, name in ipairs(names) do
    local text, trouble = Fs.read(root .. "/internal/ci/testdata/" .. name)
    local read: Testdata = { name = name, text = text, trouble = tostring(trouble) }
    out[#out + 1] = read
  end
  return out
end

--- The path and the text of each of `files`, as one text: with the code and the declarations they are compiled with, all
--- that decides whether [`tree_ci.ci_testdata`] finds nothing in them. Why a file could not be read is not in it.
function tree_ci.testdata_key(files: {Testdata}): string
  local parts: mut {string} = {}
  for _, file in ipairs(files) do
    local text = file.text
    parts[#parts + 1] = file.name .. "=" .. (if text ~= nil then Hash.hex_sha256(text) else "unread" end)
  end
  return table.concat(parts, "\0")
end

--- The Teal under `internal/ci/testdata` that fails to type-check in the checker ([`internal.build.pipeline`]), one line per complaint.
--- No leg runs these with `--standalone`: they are copied into fixture directories and run there, `cmd/*/main.tl` as
--- modules of a project the candidate builds, `retained_probe.tl` and `work_db_integrity.tl` as files, and
--- `runtime_test.tl` by `cosmic test`. Each requires `cosmic.*` modules alone and is held to a build's own strictness,
--- which a file alone is checked under ([`Pipeline.alone`]: the declarations the tool carries, and no marker), so a
--- refusal that would otherwise be met only when a leg runs it is met here; `cosmic check` in `internal/ci/` only parses
--- them. Each is read as written, and every finding of the checker is told: no marker or count holds one. A test module's
--- unused functions are no complaint (a test runner calls them); any other file's unused locals are. `files` are those of
--- `root` where the caller has read them ([`tree_ci.testdata_of`]).
function tree_ci.ci_testdata(root: string, files?: {Testdata}): {string}
  local out: mut {string} = {}
  local options, options_trouble = Pipeline.alone()
  if options == nil then return { options_trouble } end
  for _, given in ipairs(files or tree_ci.testdata_of(root)) do
    local name = given.name
    local file = "internal/ci/testdata/" .. name
    local source = given.text
    if source == nil then
      out[#out + 1] = given.trouble
    else
      -- Checked under its path below `internal/ci/testdata`, which the build leaves out of a tree as no module of it (any
      -- `testdata/` directory), and told under its own.
      local testy = name:match("_test%.tl$") ~= nil
      local made = Pipeline.checked_alone(name, source, options, testy)
      local findings: mut {Ceilings.Finding} = {}
      local codes: mut {string} = {}
      local seen: mut {string: boolean} = {}
      for _, line in ipairs(made.told) do
        local problem = line.problem
        if problem == nil then
          -- The checker's own count of a code is told again, by the markers, below, where the findings are in order of
          -- place and no heading parts them.
          local text = line.text
          if line.count == nil and text ~= SourceParse.repaired_heading(name) then
            out[#out + 1] = if text:sub(1, #name + 1) == name .. ":" then file .. text:sub(#name + 1) else text end
          end
        elseif not (testy and problem.code:find("^unused_") ~= nil) then
          findings[#findings + 1] = { code = problem.code, y = problem.y, x = problem.x, msg = problem.msg,
            fix = problem.fix }
          if seen[problem.code] ~= true then
            seen[problem.code] = true
            codes[#codes + 1] = problem.code
          end
        end
      end
      for _, line in ipairs(Ceilings.marked("checked", file, "", findings, codes, "bodies", true).lines) do
        out[#out + 1] = line.text
      end
      if made.code == nil and #made.lines == 0 then
        out[#out + 1] = file .. ": the compiler refused it"
      end
    end
  end
  return out
end

--- Whether `name`, a module a file of the CI driver requires, is one the pinned release can give it: one of the driver's,
--- which it runs from a staged copy, or of its own stdlib.
local function ci_may_require(name: string): boolean
  return String.starts_with(name, "internal.ci.") or String.starts_with(name, "cmd.ci.") or
    String.starts_with(name, "cosmic.")
end

--- The modules of `cmd/ci/` and `internal/ci/` that require a module of the tree outside them, one line each. CI runs the
--- two on the pinned release from a copy staged alone, so a require of `internal.build.*` or `lang.*` resolves in the
--- tree's own run and fails only there. Fixtures (`internal/ci/fixtures/`) and `internal/ci/testdata/` are copied into
--- projects of their own and are left out.
function tree_ci.ci_requires(root: string): {string}
  local out: mut {string} = {}
  local names: mut {string} = {}
  for _, directory in ipairs({ "cmd/ci/", "internal/ci/" }) do
    local listed, _ = Fs.walk(root .. "/" .. directory)
    for _, name in ipairs(listed or {}) do
      local file = directory .. name
      if name:match("%.tl$") ~= nil and not identity.is_driver_fixture(file) and
          not String.starts_with(file, "internal/ci/testdata/") then
        names[#names + 1] = file
      end
    end
  end
  table.sort(names)
  for _, file in ipairs(names) do
    local source, _ = Fs.read(root .. "/" .. file)
    if source ~= nil then
      for _, name in ipairs(tree_common.required_modules(source, file, Hash.hex_sha256(source))) do
        if not ci_may_require(name) then
          local line = file .. ": requires `" .. name .. "`, which the pinned release does not hold; " ..
            "the CI driver may require only cmd.ci.*, internal.ci.* and cosmic.*"
          out[#out + 1] = line
        end
      end
    end
  end
  return out
end

return tree_ci
