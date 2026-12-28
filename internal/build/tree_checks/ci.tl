--- Tree checks for `internal/ci/`: every file in `internal/ci/testdata` type-checks standalone, and every module in
--- the CI driver requires only `cmd.ci.*`, `internal.ci.*`, and `cosmic.*`.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")
local SourceParse = require("lang.source_parse")
local identity = require("internal.build.identity")
local tree_common = require("internal.build.tree_checks.common")
local Alone = require("lang.alone")
local Ceilings = require("lang.ceilings")
local _ = require("internal.build.reads.all")
local record tree_ci
end

--- A Teal file under `internal/ci/testdata`: its path relative to that directory, and either its text or the error
--- message if reading failed.
local record Testdata
  name: string
  text?: string
  trouble: string
end

--- Returns the Teal files under `internal/ci/testdata` in the tree at `root`, sorted by path.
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

--- Returns a key string combining the path and text of each file in `files`. Together with the code and declarations
--- they are compiled with, this captures everything that determines whether [`tree_ci.ci_testdata`] reports no
--- findings. Read errors are excluded.
function tree_ci.testdata_key(files: {Testdata}): string
  local parts: mut {string} = {}
  for _, file in ipairs(files) do
    local text = file.text
    parts[#parts + 1] = file.name .. "=" .. (if text ~= nil then Hash.hex_sha256(text) else "unread" end)
  end
  return table.concat(parts, "\0")
end

--- Returns one line per finding for each Teal file under `internal/ci/testdata` that fails to type-check
--- ([`internal.build.pipeline`]). No leg runs these files with `--standalone`. They are copied into fixture
--- directories and run there: `cmd/*/main.tl` as modules of a project the candidate builds, `retained_probe.tl` and
--- `work_db_integrity.tl` as files, and `runtime_test.tl` by `cosmic test`. Each file requires only `cosmic.*`
--- modules and is checked under a build's own strictness ([`Alone.options`]: the declarations the tool carries, with
--- no markers). Checking them here catches errors that would otherwise appear only when a leg runs them, because
--- `cosmic check` in `internal/ci/` only parses them. Each file is read as written, and every finding is reported
--- with no markers or counts suppressing it. Unused functions in a test module are not reported (a test runner calls
--- them), while unused locals in other files are reported. Pass `files` if you have already read them from `root`
--- ([`tree_ci.testdata_of`]).
function tree_ci.ci_testdata(root: string, files?: {Testdata}): {string}
  local out: mut {string} = {}
  local options, options_trouble = Alone.options()
  if options == nil then return { options_trouble } end
  for _, given in ipairs(files or tree_ci.testdata_of(root)) do
    local name = given.name
    local file = "internal/ci/testdata/" .. name
    local source = given.text
    if source == nil then
      out[#out + 1] = given.trouble
    else
      -- Checks the file under its path below `internal/ci/testdata` (the build skips any `testdata/` directory) and
      -- reports findings under its full path.
      local testy = name:match("_test%.tl$") ~= nil
      local made = Alone.checked(name, source, options, testy)
      local findings: mut {Ceilings.Finding} = {}
      local codes: mut {string} = {}
      local seen: mut {string: boolean} = {}
      for _, line in ipairs(made.told) do
        local problem = line.problem
        if problem == nil then
          -- Skip the checker's own code counts and headings: the markers below report them again with findings
          -- ordered by location and without headings separating them.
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

--- Returns true if `name` is a module the pinned release can provide to the CI driver: either one of the driver's own
--- modules (run from a staged copy) or one from the standard library.
local function ci_may_require(name: string): boolean
  return String.starts_with(name, "internal.ci.") or String.starts_with(name, "cmd.ci.") or
    String.starts_with(name, "cosmic.")
end

--- Returns one line for each module in `cmd/ci/` or `internal/ci/` that requires a tree module outside those
--- directories. CI runs both directories on the pinned release from a standalone staged copy, so requiring
--- `internal.build.*` or `lang.*` resolves locally in the tree but fails in CI. Fixtures (`internal/ci/fixtures/`)
--- and `internal/ci/testdata/` are copied into their own projects and are excluded.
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
