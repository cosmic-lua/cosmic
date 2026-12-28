--- The bridge's Teal half: build the database and portable artifact.
---
--- Every boot runs this on the freshly built host core. The pinned bootstrap cosmic starts zig. No tree-built tool is
--- needed. The C entry has already built the compiler from the seed (the Lua the pinned release wrote for the files
--- of [`internal/build/seed.txt`], compiled again by itself, core/bridge.lua) and installed a searcher that compiles
--- `.tl` files straight from the tree with it. Everything from here is ordinary cosmic code.

local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local identity = require("internal.build.identity")
local importer = require("internal.build.importer")
local refusals = require("internal.build.refusals")
local shared_compiles = require("internal.build.shared_compiles")
local stamps = require("internal.build.stamps")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local clock = require("internal.build.clock")
local artifact = require("internal.build.artifact")
local build_paths = require("internal.build.paths")
local exit_status = require("internal.build.exit_status")
local plural = require("lang.plural")
local tree = require("internal.build.tree")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")

local log = Log.new("cosmic")

--- What `stage` leaves for the assembly and the summary.
local record Staged
  files: integer
  parsed: integer
  parses_shared: integer
  compiled: integer
  modules_shared: integer
  --- Milliseconds the stage took, from its own start.
  elapsed_ms: integer
end

--- Returns the path to the stamp file beside the carried database, where a stage vouches for the database it wrote.
local function stamp_path(output: build_paths.Layout): string
  return output.carried .. ".stamp"
end

--- Returns the exit status for a stage that produced nothing. If `refused` is true (the tree's checker refused the
--- tree), writes the refusal marker ([`Layout.refused`] of [`internal.build.paths`]).
local function unstaged(output: build_paths.Layout, refused: boolean): integer
  if not refused then return 1 end
  local _, _ = Fs.write(output.refused, "")
  return exit_status.uncompiled
end

--- The stamp's fields, in the order it keeps them.
local stamp_fields <const>: {string} = { "carried", "records", "files", "parsed",
  "parses_shared", "compiled", "modules_shared", "elapsed_ms" }

--- Formats the stamp text for the carried database a stage wrote: the database's digest, the digest of the target
--- records the stage ran for, and the figures for the boot summary. `--assemble` accepts only the database named by a
--- stamp, so a stale or foreign `carried.db` is refused instead of shipped. `--assemble` also uses the stamp to
--- report the whole boot's figures.
local function stamp_text(staged: Staged, carried: string, records: string): string
  local values: {string:string} = {
    carried = Hash.hex_sha256(carried),
    records = Hash.hex_sha256(records),
    files = tostring(staged.files),
    parsed = tostring(staged.parsed),
    parses_shared = tostring(staged.parses_shared),
    compiled = tostring(staged.compiled),
    modules_shared = tostring(staged.modules_shared),
    elapsed_ms = tostring(staged.elapsed_ms),
  }
  local lines: mut {string} = {}
  for _, field in ipairs(stamp_fields) do
    lines[#lines + 1] = field .. "=" .. assert(values[field], "every stamp field has a value")
  end
  return table.concat(lines, "\n") .. "\n"
end

--- What a stamp vouches for: the stage's figures and the digest of the
--- carried database it wrote.
local record Stamp
  staged: Staged
  carried: string
end

--- Parses `text` as a stamp matching `records`. Returns nil and an error message if `text` is invalid or does not
--- match `records`.
local function read_stamp(text: string, records: string): Stamp?, string
  local values: mut {string:string} = {}
  for field, value in text:gmatch("([%a_]+)=(%x+)\n") do
    values[field] = value
  end
  for _, field in ipairs(stamp_fields) do
    if values[field] == nil then
      return nil, "the stage's stamp lacks " .. field
    end
  end
  if values["records"] ~= Hash.hex_sha256(records) then
    return nil, "the stage's stamp is for other target records"
  end
  return { carried = values["carried"]!, staged = {
    files = math.tointeger(values["files"]) or 0,
    parsed = math.tointeger(values["parsed"]) or 0,
    parses_shared = math.tointeger(values["parses_shared"]) or 0,
    compiled = math.tointeger(values["compiled"]) or 0,
    modules_shared = math.tointeger(values["modules_shared"]) or 0,
    elapsed_ms = math.tointeger(values["elapsed_ms"]) or 0,
  } }, ""
end

--- Closes the working database and logs `trouble`. Returns what [`stage`] returns when it stops: nil (no staged
--- result) and false (the tree was not refused).
local function given_up(handle: work.Handle, trouble: string): Staged?, boolean
  local _, _ = work.close(handle)
  log:complain("boot: " .. trouble)
  return nil, false
end

--- Stages the tree into the build directory's working database, parses and compiles it, and writes the projection and
--- carried database beside the tool. This is everything the Teal half of a boot does before the raw cores matter. On
--- failure, logs the reason and returns nil plus whether the tree was refused (a checker finding or a source that
--- does not parse, with no file moved during the stage, so a boot of any core would refuse it alike).
local function stage(root: string, output: build_paths.Layout, started: integer): Staged?, boolean
  local made, mkdir_trouble = Fs.mkdirs(output.bin)
  if not made then
    log:complain("boot: " .. tostring(mkdir_trouble))
    return nil, false
  end
  local handle, open_trouble = work.open(root, output.directory, "boot")
  if handle == nil then
    log:complain("boot: " .. open_trouble)
    return nil, false
  end
  local standing, standing_trouble = tree.booted(root)
  if standing == nil then
    return given_up(handle, standing_trouble)
  end
  local staged, stage_trouble = work.stage(handle, standing)
  if staged == nil then
    return given_up(handle, stage_trouble)
  end
  local fingerprint, print_trouble = identity.record_fingerprint(handle.db, handle.root)
  if fingerprint == nil then
    return given_up(handle, print_trouble)
  end
  -- Read from the tree itself, as zig reads vendor/cacert: the zones
  -- are data, which no patch record edits.
  local zones, zones_trouble = work.read_zoneinfo(root .. "/vendor/tzdata/zoneinfo")
  if zones == nil then
    return given_up(handle, zones_trouble)
  end
  local zoned, zoned_trouble = work.put_zoneinfo(handle, zones)
  if not zoned then
    return given_up(handle, zoned_trouble)
  end
  -- Likewise the files cosmic.web serves under /_web/, hashed here.
  local web, web_trouble = work.read_web_assets(root .. "/vendor")
  if web == nil then
    return given_up(handle, web_trouble)
  end
  local web_put, web_put_trouble = work.put_web_assets(handle, web)
  if not web_put then
    return given_up(handle, web_put_trouble)
  end

  -- Keyed by the tree's own code, which is this boot's: the bridge runs the tree's build code
  -- ([`importer.compile_tree`]). A source that compilation refuses before checking (such as one that does not parse
  -- or a reserved directory) is reported through `outcome`. It counts as a refusal of the tree, just like a checker
  -- finding.
  local outcome = importer.telling()
  local needs: importer.Wanted? = nil
  if Env.get("COSMIC_BOOT_TESTS") == "0" and Env.get("COSMIC_BOOT_WHOLE") ~= "1" then
    needs = importer.but_tests
  end
  local result, compile_trouble = importer.compile_tree(handle, false, shared_compiles.for_build(), outcome, needs)
  if result == nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
    local moved_paths, _ = work.moved_since_stage(handle)
    local _, _ = work.close(handle)
    log:complain("boot: " .. compile_trouble)
    return nil, outcome.refused and (moved_paths == nil or #moved_paths == 0)
  end
  -- The checker continues past a refused module to report every refusal. No tool is written from a refused tree
  -- unless the checker refused only files that the tool does not carry ([`refusals.boot_goes_on`]): tests, a root
  -- script, or another app.
  local refused = result.refused
  if refusals.boot_goes_on(refused, result.refusal_roots, Env.get("COSMIC_BOOT_WHOLE")) then
    log:complain(refusals.text(refused, result.refusal_roots or {}, output.findings))
    log:complain("boot: " .. refusals.written_without_uncarried())
  elseif #refused > 0 then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
    local moved_paths, _ = work.moved_since_stage(handle)
    local _, _ = work.close(handle)
    log:complain(refusals.text(refused, result.refusal_roots or {}, output.findings))
    -- Files that moved during the stage may be what the checker refused. A later boot may not refuse them.
    if moved_paths ~= nil and #moved_paths > 0 then
      log:complain("boot: " .. work.moved_line(moved_paths))
      return nil, false
    end
    log:complain("boot: the tree did not build, so no tool is written from it")
    -- The words of the `cosmic fix` that started this boot ([`internal.build.reboot`]). bin/zig sees what is written here
    -- as a change of the sources during the build, and builds again.
    local mends = Env.get("COSMIC_BOOT_MENDS")
    if mends ~= nil then
      local words: mut {string} = {}
      for word in mends:gmatch("[^\n]+") do
        words[#words + 1] = word
      end
      local FixMend = require("internal.build.fix.mend")
      for _, line in ipairs(FixMend.said(FixMend.write(root, words, result.own_refused or {}))) do
        log:complain("boot: " .. line)
      end
    end
    return nil, true
  end
  -- With the tests left out, the database written here is not a projection of the tree, though the tool is carried
  -- from it just as it would be from a projection. Any projection left by an earlier build stays in place (as beside
  -- a tool written by a rebuild). The run this boot is for, or the next run that reads a projection, builds its own.
  local whole = result.apart == nil
  local database_path = if whole then output.projection else output.part end
  local written, write_trouble =
    writer.write_result(handle, database_path, result)
  local _, _ = work.record(handle, clock.elapsed_ms(started), staged, result.compiled,
    result.cached, if written then "PASS" else "FAIL" end)
  if not written then
    return given_up(handle, write_trouble)
  end

  -- The tool carries the projection without the tree's own tests and
  -- examples, which `cosmic test` reads from the projection itself.
  local carried, carry_trouble = writer.carried(database_path, output.carried, stamps.fill)
  if not carried then
    return given_up(handle, carry_trouble)
  end
  local closed, close_trouble = work.close(handle)
  if not closed then
    log:complain("boot: " .. close_trouble)
    return nil, false
  end
  return {
    files = staged.files,
    parsed = result.parses.parsed,
    parses_shared = result.parses.shared,
    compiled = result.compiled,
    modules_shared = result.shared,
    elapsed_ms = clock.elapsed_ms(started),
  }, false
end

local function describe(staged: Staged): string
  return plural.count(staged.files, "file") .. " staged, " ..
    plural.count(staged.parsed, "source") .. " parsed, " ..
    tostring(staged.parses_shared) .. " taken from another checkout, " ..
    plural.count(staged.compiled, "module") .. " compiled, " ..
    tostring(staged.modules_shared) .. " taken from another checkout"
end

--- Writes `tool`: the artifact prefix over every raw core in `images`, followed by the carried database that `stage`
--- wrote. `tool` is written last and whole, so any earlier failure leaves the previous tool in place. A core with a
--- decoder stub in `stubs` is stored compressed beside its stub ([`artifact.Packing`]). The remaining cores are
--- stored raw. `expected` is the digest the database must have. Returns the database's length, or logs the reason and
--- returns nil on failure.
local function assemble(manifest_records: string, images: {string:string},
                        stubs: {string:string}?,
                        selected_configuration: integer,
                        carried: string, expected: string,
                        tool: string): integer?
  local database, read_trouble = Fs.read(carried)
  if database == nil then
    log:complain("boot: " .. tostring(read_trouble))
    return nil
  end
  if Hash.hex_sha256(database) ~= expected then
    log:complain("boot: " .. carried ..
        " is not the database the last stage stamped")
    return nil
  end
  local packing: artifact.Packing? = nil
  if stubs ~= nil then
    packing = {
      stubs = stubs,
      compress = function(core: string): string?, string
        local framed, why = Compress.encode("zstd", core, { level = artifact.zstd_level() })
        if framed == nil then return nil, tostring(why) end
        return framed, ""
      end,
    }
  end
  local prefix, prefix_trouble = artifact.prefix(manifest_records, images,
    selected_configuration, packing)
  if prefix == nil then
    log:complain("boot: " .. prefix_trouble)
    return nil
  end
  local program, program_trouble = artifact.program(prefix, database)
  if program == nil then
    log:complain("boot: " .. program_trouble)
    return nil
  end
  local published, publish_trouble =
    Fs.write(tool, program, 0x1ed)
  if not published then
    log:complain("boot: " .. tostring(publish_trouble))
    return nil
  end
  return #database
end

--- Runs one half of a boot, named by slot 4 of `argv`:
---
--- - `--stage` does the Teal work (staging, parsing, compiling, the database and the carried database) without
---   reading any raw core. It removes the previous stamp first, then ends by writing a new stamp beside `carried.db`
---   with the database's digest, the records it ran for, its figures and its time.
--- - `--assemble` reads every raw core and the carried database left by `--stage`, then writes the tool. It refuses a
---   `carried.db` or records that the stamp does not name, so the step graph is not all that pairs the two halves.
---   Its `boot: ` summary reports both halves.
---
--- `bin/zig build boot` runs `--stage` as soon as the host core is linked and `--assemble` once every core is linked,
--- so cores that only `--assemble` reads do not delay the Teal work.
---
--- `--assemble` stores each release core compressed beside the decoder stub for its target
--- ([`internal.build.paths.stub`]; the wasm core has no stub), producing the tool that CI verifies. The checked core
--- stays raw, and every core in a `--host-only` boot stays raw.
---
--- A leading `--host-only` (before `--stage` or `--assemble`) means the tool carries only the host's raw core.
--- `--assemble` reads no other core and puts [`artifact.placeholder`] where each other target's core goes, in the
--- same portable layout that the core accepts, so the tool runs like a tool with every core. Every core is raw
--- because the single compression a boot does is not worth the seconds it takes when a copy of the tool is not what
--- is built. `cosmic build` of a portable program refuses a `--host-only` tool ([`internal.build.embed`]). Without
--- `--host-only`, `--assemble` reads every raw core and produces the tool that CI verifies, byte for byte.
---
--- `argv` is the command line: slot 5 is the host target, slot 6 is the generated release target record file, and
--- slot 7 is the working directory. For `--assemble`, slots 8 through 10 optionally name the checked raw core, the
--- record file with its entry added, and the directory to write the checked tool to. `bin/zig build sanitized` writes
--- the checked tool over the database left by the release core's stage, which does not depend on the core that staged
--- it.
--- @entry the module's value, which `bin/zig build boot` runs
local function boot(root: string, argv: {string}): integer
  local started = Clock.monotonic_ns()
  local first = 4
  local host_only = false
  if argv[first] == "--host-only" then
    host_only = true
    first = first + 1
  end
  --- Returns slot `n` of the command line, counted without a leading `--host-only`.
  local function slot(n: integer): string?
    return argv[n + first - 4]
  end
  local mode = slot(4)
  if mode ~= "--stage" and mode ~= "--assemble" then
    log:complain("boot: " .. "the command line names no boot mode (--stage or --assemble)")
    return 1
  end
  local host = slot(5)
  if host == nil or host == "" then
    log:complain("boot: " .. "the command line names no host target")
    return 1
  end
  -- The build directory bin/zig resolved and handed zig as its prefix.
  local working_directory = slot(7)
  if working_directory == nil or working_directory == "" then
    log:complain("boot: " .. "the command line names no working directory")
    return 1
  end
  local working = build_paths.under(working_directory)

  local records_path = slot(6)
  if records_path == nil or records_path == "" then
    log:complain("boot: " .. "the command line names no target records")
    return 1
  end
  local records, records_trouble = Fs.read(records_path)
  if records == nil then
    log:complain("boot: " .. tostring(records_trouble))
    return 1
  end
  if mode == "--stage" and slot(8) ~= nil then
    log:complain("boot: " .. "a stage takes no checked core")
    return 1
  end

  local targets: mut {string} = {}
  local images: mut {string:string} = {}
  local stubs: mut {string:string} = {}
  local host_id: string? = nil
  local host_os: string? = nil
  local host_arch: string? = nil
  for line in records:gmatch("[^\n]+") do
    local id, configuration_id, configuration, target, uname_os, uname_arch =
      line:match("^(%d+)\t(%d+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)$")
    if id == nil or configuration_id ~= "1" or configuration ~= "release" or
        target == nil or uname_os == nil or uname_arch == nil then
      log:complain("boot: " .. "invalid generated release target record")
      return 1
    end
    -- `--stage` never reads a raw core. Avoiding that read is why it runs before cores other than this process's own
    -- exist.
    if mode ~= "--stage" then
      local image: string?
      local failure = ""
      if host_only and target ~= host then
        image = artifact.placeholder(target)
      else
        local read, why = Fs.read(build_paths.core(working, target))
        image, failure = read, if why ~= nil then tostring(why) else "" end
      end
      if image == nil then
        log:complain("boot: " .. failure)
        return 1
      end
      images[target] = image
      if not host_only and artifact.launched(math.tointeger(tonumber(id)) or 0) then
        local stub, stub_failure = Fs.read(build_paths.stub(working, target))
        if stub == nil then
          log:complain("boot: " .. tostring(stub_failure))
          return 1
        end
        stubs[target] = stub
      end
    end
    targets[#targets + 1] = target
    if target == host then
      host_id, host_os, host_arch = id, uname_os, uname_arch
    end
  end
  if #targets == 0 then
    log:complain("boot: " .. "the generated target list is empty")
    return 1
  end
  if host_id == nil then
    log:complain("boot: " .. "the host is absent from generated target records")
    return 1
  end

  local output = working
  local selected_configuration = 1
  local manifest_records = records
  local checked_path = slot(8)
  if checked_path ~= nil then
    local checked_records_path = slot(9)
    if checked_records_path == nil then
      log:complain("boot: " .. "checked boot names no checked target records")
      return 1
    end
    -- Otherwise, the checked tool would replace the release tool.
    local output_directory = slot(10)
    if output_directory == nil then
      log:complain("boot: " .. "checked boot names no output directory")
      return 1
    end
    output = build_paths.under(output_directory)
    local checked, checked_trouble = Fs.read(checked_path)
    if checked == nil then
      log:complain("boot: " .. tostring(checked_trouble))
      return 1
    end
    local checked_records, checked_records_trouble = Fs.read(checked_records_path)
    if checked_records == nil then
      log:complain("boot: " .. tostring(checked_records_trouble))
      return 1
    end
    if not String.starts_with(checked_records, records) then
      log:complain("boot: " .. "checked records do not begin with release records")
      return 1
    end
    local extra = checked_records:sub(#records + 1)
    local checked_id, checked_configuration_id, checked_configuration,
      checked_name, checked_os, checked_arch =
      extra:match("^(%d+)\t(%d+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\n$")
    if checked_id ~= host_id or checked_configuration_id ~= "2" or
        checked_configuration ~= "sanitized" or checked_name == nil or
        checked_os ~= host_os or checked_arch ~= host_arch then
      log:complain("boot: " .. "invalid generated checked target record")
      return 1
    end
    images[checked_name] = checked
    manifest_records = checked_records
    selected_configuration = 2
  end

  if mode == "--stage" then
    -- Remove any previous stamp first, so an interrupted stage leaves the assembly nothing to trust.
    local _, _ = Fs.remove(stamp_path(working))
    local _, _ = Fs.remove(working.refused)
    local made, refused = stage(root, working, started)
    if made == nil then return unstaged(working, refused) end
    local database, read_trouble = Fs.read(working.carried)
    if database == nil then
      log:complain("boot: " .. tostring(read_trouble))
      return 1
    end
    local stamped, stamp_trouble =
      Fs.write(stamp_path(working), stamp_text(made, database, records))
    if not stamped then
      log:complain("boot: " .. tostring(stamp_trouble))
      return 1
    end
    local _, _ = Fs.stderr:write("stage: " .. describe(made) .. ", " .. clock.took(started) .. "\n")
    return 0
  end
  local text, text_trouble = Fs.read(stamp_path(working))
  if text == nil then
    log:complain("boot: " .. tostring(text_trouble))
    return 1
  end
  local stamped, stamp_trouble = read_stamp(text, records)
  if stamped == nil then
    log:complain("boot: " .. stamp_trouble)
    return 1
  end
  local made, mkdir_trouble = Fs.mkdirs(output.bin)
  if not made then
    log:complain("boot: " .. tostring(mkdir_trouble))
    return 1
  end
  local staged = stamped.staged
  local database_length = assemble(manifest_records, images,
    if host_only then nil else stubs end, selected_configuration,
    working.carried, stamped.carried, output.tool)
  if database_length == nil then return 1 end

  -- The time of the stage (which may have run while other cores linked) plus the time of this run.
  local total_ms = staged.elapsed_ms + clock.elapsed_ms(started)
  local _, _ = Fs.stderr:write("boot: " .. plural.count(#targets, "target") ..
      (if host_only then " (the host's core only)" else "" end) .. ", " ..
      describe(staged) .. ", " ..
      plural.count(database_length, "database byte") .. ", " .. tostring(total_ms) .. " ms\n")
  return 0
end

return boot
