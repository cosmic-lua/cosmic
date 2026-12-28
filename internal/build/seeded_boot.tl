--- Boots from a core that a release already carries, without zig. [`bin/zig`] tries this first for
--- `bin/zig build boot`, running it standalone on the bootstrap cosmic just as internal/build/zig.tl runs
--- internal/build/patch.tl.
---
---     cosmic --standalone internal/build/seeded_boot.tl <root> <output> <patched manifest>
---
--- A core depends only on the C sources it is built from, and a release's core matches the bytes zig builds here from
--- the same C. When the tree's C matches the release named in internal/ci/cosmic-driver.pin, the boot takes that
--- release's core for the host and runs the bridge on it ([`internal/build/boot.tl`]'s `--stage` and `--assemble`),
--- as build.zig does after zig builds a core. This skips fetching zig and compiling C: 108 s of a cold boot's 237 s
--- on a four-core host.
---
--- That release runs this script, so its core is the core this process runs on. The checkout names its commit on the
--- pin's first line, along with its digest, which [`bin/cosmic-bootstrap`] verifies. No other release is tried,
--- because nothing but its own SHA256SUMS would vouch for it.
---
--- Git determines whether the tree's C matches the release's C. The files under `c_inputs` in the release's commit
--- must match the index in mode and contents, the working tree must match the index there, and no file there may be
--- untracked. internal/build/zig.tl runs this script again if a source changed while it ran, so the checked C is the
--- C the boot ends with. If the checkout lacks the commit, it is fetched without its files into a separate repository
--- for this run; the checkout's repository is only read and never written. If the tree is not a git checkout, the
--- commit cannot be obtained, or the C differs, there is no match and [`bin/zig`] builds the core.
---
--- A caller-supplied zig (COSMIC_ZIG, ZIG_LIB_DIR) or a replacement bootstrap cosmic (COSMIC_BOOTSTRAP) is also no
--- match. The first requests that zig's core, and the second's core is not the pinned release's core.
---
--- COSMIC_BOOT_SEED=pin uses only commits already in the checkout without network access. `0` disables the seeded
--- boot. Any other value is refused, and zig builds the core ([`SeededBoot.plan`]).
---
--- Exits 0 if the tree is booted, 4 if the release's core does not match the tree (leaving the build directory
--- unchanged), and 1 if a boot it starts fails.

-- TODO: run the two C checks that a zig boot runs (build.zig's strnlen-check and environment-check) and install the
-- host's cosmic-unzstd during a seeded boot. Currently a seeded boot skips them because CI already ran the checks on
-- the release's core, and any stub installed by an earlier zig boot remains in place. This waits on the release
-- carrying the stub where a script can take it, as it carries the core.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local record SeededBoot
  --- What a boot asks of the network.
  record Plan
    --- If true, the pinned release's commit is not fetched when the checkout lacks it.
    offline: boolean
  end
  listed: function(text: string): string
  --- Returns the boot plan for COSMIC_BOOT_SEED value `mode`. Unset or empty selects the pinned release, and `pin`
  --- selects it without network access. Returns nil and "" for `0` (building the core with zig), or nil and an error
  --- message for any other value.
  plan: function(mode: string): Plan?, string
  mut vendored: {string}
  mut c_inputs: {string}
  mut refused: integer
  failed_status: function(mode: string, code?: integer): integer
  mut records: string
end

--- Tree paths that a core's bytes are built from: the core's own sources (except its Teal, which `listed` excludes),
--- the build script and the zig it names, the vendored trees, and the patch records and what applies them.
SeededBoot.c_inputs = { "core", "build.zig", "internal/build/aws_lc.zig", "internal/build/vendor_libs.zig", "internal/build/wasm.zig", "build.zig.zon", "bin/zig.pin", "internal/build/patch.tl", "patch",
  "vendor" }

--- The patched trees build.zig installs under the build directory's
--- `vendor/` (its `vendored` step), which the tree's own checks read.
SeededBoot.vendored = { "lua", "sqlite", "wuffs", "simdutf",
  "sqlite-ext", "zstd", "sha1dc", "mimalloc", "aws-lc" }

--- The release targets and wasm as build.zig's `targetRecord` writes them, which
--- the bridge reads ([`internal/build/boot.tl`]). internal/build/seeded_boot_test.tl holds
--- this to internal/build/vendor_libs.zig's `targets` and internal/build/wasm.zig's `target`.
SeededBoot.records = "1\t1\trelease\tx86_64-linux-musl\tLinux\tx86_64\n" ..
  "2\t1\trelease\taarch64-linux-musl\tLinux\taarch64\n" ..
  "3\t1\trelease\taarch64-macos\tDarwin\tarm64\n" ..
  "32\t1\trelease\twasm32-wasi\twasi\twasm32\n"

local repository <const> = "cosmic-lua/cosmic"

local function say(text: string)
  Log.new("seeded boot"):complain(text)
end

--- Returns this host's target from `records`, or nil if none matches.
local function host_target(): string?
  local name, _ = sys.uname()
  if name == nil then return nil end
  for line in SeededBoot.records:gmatch("[^\n]+") do
    local target, os, arch = line:match("^%d+\t%d+\t[^\t]+\t([^\t]+)\t([^\t]+)\t([^\t]+)$")
    if os == name.sysname and arch == name.machine then return target end
  end
  return nil
end

--- Runs git in `directory` with `words`, with a one-minute timeout and no interactive prompts. Returns the result, or
--- nil if git cannot start.
local function git(directory: string, words: {string}): Child.Result?
  local program, _ = Proc.find("git")
  if program == nil then return nil end
  local argv: mut {string} = { program, "-C", directory }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local env: mut {string:string} = {}
  for name, value in pairs(Env.all()) do
    env[name] = value
  end
  env["GIT_TERMINAL_PROMPT"] = "0"
  local result, _ = Child.run(argv, { env = env, stdout = "capture", stderr = "capture",
    timeout_ns = 60 * 1000000000 })
  return result
end

--- Returns the files listed in `text` as sorted lines, one per file with its mode, the name of its contents and its
--- path. Accepts either of git's two listings: `ls-tree -r` (`<mode> blob <name>\t<path>`) or `ls-files -s`
--- (`<mode> <name> <stage>\t<path>`). Omits the core's Teal files and the native host, because no core is built from them.
function SeededBoot.listed(text: string): string
  local lines: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local mode, name, path = line:match("^(%d+) blob (%x+)\t(.+)$")
    if mode == nil then mode, name, path = line:match("^(%d+) (%x+) %d+\t(.+)$") end
    if mode ~= nil and name ~= nil and path ~= nil and
        not (path:sub(1, 5) == "core/" and path:sub(-3) == ".tl") and path:sub(1, 12) ~= "core/native/" then
      lines[#lines + 1] = mode .. " " .. name .. " " .. path
    end
  end
  table.sort(lines)
  return table.concat(lines, "\n")
end

--- Returns `words` followed by `--` and each path in `c_inputs`.
local function over_c(words: {string}): {string}
  local out: mut {string} = {}
  for _, word in ipairs(words) do
    out[#out + 1] = word
  end
  out[#out + 1] = "--"
  for _, path in ipairs(SeededBoot.c_inputs) do
    out[#out + 1] = path
  end
  return out
end

--- Checks whether the working tree at `root` has the same C as `commit`. Returns "" if it matches, or a reason if
--- not. Fetches `commit` into a repository under `work` if the checkout lacks it, unless `offline` is true.
local function same_c(root: string, commit: string, work: string, offline: boolean): string
  local short = commit:sub(1, 12)
  local have = git(root, { "cat-file", "-e", commit .. "^{commit}" })
  if have == nil then return "git failed to start, or the tree is not a checkout" end
  local from = root
  if not have.ok then
    if offline then return "the checkout does not have commit " .. short end
    from = work .. "/release.git"
    local made = git(work, { "init", "--quiet", "--bare", from })
    local fetched = if made ~= nil and made.ok then
      git(from, { "fetch", "--quiet", "--depth", "1", "--filter=blob:none",
        "https://github.com/" .. repository, commit }) else nil end
    if fetched == nil or not fetched.ok then
      return "the commit " .. short .. " cannot be fetched"
    end
  end
  local theirs = git(from, over_c({ "ls-tree", "-r", commit }))
  local ours = git(root, over_c({ "ls-files", "-s" }))
  if theirs == nil or not theirs.ok or ours == nil or not ours.ok then
    return "git cannot list the C files"
  end
  local wanted = SeededBoot.listed(theirs.stdout or "")
  if wanted == "" or wanted ~= SeededBoot.listed(ours.stdout or "") then
    return "its C files differ from " .. short .. "'s"
  end
  local edited = git(root, over_c({ "diff", "--quiet" }))
  if edited == nil or edited.code ~= 0 then return "its C files have unstaged edits" end
  local others = git(root, over_c({ "ls-files", "--others" }))
  if others == nil or not others.ok then return "git cannot list the C files" end
  for path in (others.stdout or ""):gmatch("[^\n]+") do
    if not (path:sub(1, 5) == "core/" and path:sub(-3) == ".tl") then
      return "it has an untracked C file: " .. path
    end
  end
  return ""
end

--- Returns the core this process runs on if it was started from a portable artifact ([`Proc.relaunch`]), or nil
--- otherwise.
local function own_core(): string?
  local relaunch, _ = Proc.relaunch()
  if relaunch == nil then return nil end
  return relaunch.argv[1]
end

function SeededBoot.plan(mode: string): SeededBoot.Plan?, string
  if mode == "" then return { offline = false }, "" end
  if mode == "pin" then return { offline = true }, "" end
  if mode == "0" then return nil, "" end
  return nil, "COSMIC_BOOT_SEED is " .. mode .. ": set it to 0 or pin, or leave it unset; building the core with zig"
end

--- A release's core, and what to call the release.
local record Match
  core: string
  named: string
end

--- Returns the pinned release's core if it matches the tree, or nil and a reason if not.
local function matching_core(root: string, work: string, plan: SeededBoot.Plan): Match?, string
  local pin, _ = Fs.read(root .. "/internal/ci/cosmic-driver.pin")
  local pinned = (pin or ""):match("^(%x+)\n")
  local core = own_core()
  if pinned == nil then return nil, "internal/ci/cosmic-driver.pin names no release" end
  if core == nil then return nil, "this cosmic was started from no release" end
  local why = same_c(root, pinned, work, plan.offline)
  if why ~= "" then return nil, why end
  return { core = core, named = "the pinned release " .. pinned:sub(1, 12) }, ""
end

--- Copies the file at `from` to `to` and marks it executable.
local function place(from: string, to: string): boolean, string
  local data, trouble = Fs.read(from)
  if data == nil then return false, tostring(trouble) end
  local aside = to .. ".part." .. tostring(Proc.pid())
  local written, write_trouble = Fs.write(aside, data)
  if not written then return false, tostring(write_trouble) end
  local made, mode_trouble = Fs.chmod(aside, 0x1ed)
  if not made then return false, tostring(mode_trouble) end
  local moved, move_why = Fs.rename(aside, to)
  if not moved then return false, tostring(move_why) end
  return true, ""
end

--- Installs the patched trees `manifest` names under `output`'s `vendor/`,
--- as build.zig's `vendored` step does.
local function install_vendor(manifest: string, output: string): boolean, string
  local text, trouble = Fs.read(manifest)
  if text == nil then return false, tostring(trouble) end
  local places: mut {string:string} = {}
  for name, directory in text:gmatch("([^\t\n]+)\t([^\n]+)\n") do
    places[name] = directory
  end
  for _, name in ipairs(SeededBoot.vendored) do
    local from = places[name]
    if from == nil then return false, "the patched trees' manifest names no " .. name end
    local to = output .. "/vendor/" .. name
    local _, _ = Fs.remove_tree(to)
    local made, make_trouble = Fs.mkdirs(output .. "/vendor")
    if not made then return false, tostring(make_trouble) end
    local copied, copy_trouble = Fs.copy_tree(from, to)
    if not copied then return false, tostring(copy_trouble) end
  end
  return true, ""
end

--- Compiles the seed's files with this cosmic, as build.zig's
--- `seedCompiler` does, into `into`.
local function compile_seed(root: string, into: string): boolean, string
  local listing, trouble = Fs.read(root .. "/internal/build/seed.txt")
  if listing == nil then return false, tostring(trouble) end
  local relaunch, _ = Proc.relaunch()
  if relaunch == nil then return false, "this cosmic has no artifact to start again" end
  local argv: mut {string} = {}
  for _, word in ipairs(relaunch.argv) do
    argv[#argv + 1] = word
  end
  argv[#argv + 1] = "compile"
  argv[#argv + 1] = "-o"
  argv[#argv + 1] = into
  for name in listing:gmatch("[^\n]+") do
    argv[#argv + 1] = name
  end
  local env: mut {string:string} = {}
  for name, value in pairs(Env.all()) do
    env[name] = value
  end
  for name, value in pairs(relaunch.env) do
    env[name] = value
  end
  local result, run_trouble = Child.run(argv, { cwd = root, env = env, fds = relaunch.fds,
    stdout = "capture", stderr = "capture", timeout_ns = Child.FOREVER })
  if result == nil then return false, tostring(run_trouble) end
  if not result.ok then
    return false, "the seed did not compile: " .. (result.stderr or "") .. (result.stdout or "")
  end
  return true, ""
end

--- The exit status of a seeded boot when the tree's checker refuses the stage (internal/build/boot.tl exits
--- [`exit_status.uncompiled`], 4). A zig boot runs the same checker on the same C and would refuse the tree the same
--- way, after already reporting why. internal/build/zig.tl treats this status as the end of the boot.
SeededBoot.refused = 3

--- Returns the status of a seeded boot when bridge step `mode` (`--stage` or `--assemble`) exits with a `code` other
--- than 0. Returns [`SeededBoot.refused`] if a stage exits with 4, which is the tree's refusal. Returns 1 for any
--- other failure, which zig may mend.
function SeededBoot.failed_status(mode: string, code?: integer): integer
  if mode == "--stage" and code == 4 then return SeededBoot.refused end
  return 1
end

--- Boots the tree at `root` into `output` on `core` and returns the exit status for [`SeededBoot.main`]: 0 if it
--- booted, [`SeededBoot.refused`] if the tree's checker refused the stage (which already reported why), or 1 and an
--- error message otherwise.
local function boot(root: string, output: string, manifest: string, core: string, target: string,
                    work: string): integer, string
  local seed = work .. "/seed"
  local compiled, compile_trouble = compile_seed(root, seed)
  if not compiled then return 1, compile_trouble end
  local records = work .. "/targets.tsv"
  local wrote, write_trouble = Fs.write(records, SeededBoot.records)
  if not wrote then return 1, tostring(write_trouble) end
  local installed, install_trouble = install_vendor(manifest, output)
  if not installed then return 1, install_trouble end
  local directory = output .. "/core/" .. target
  local made, make_trouble = Fs.mkdirs(directory)
  if not made then return 1, tostring(make_trouble) end
  local own = directory .. "/cosmic-core"
  local placed, place_trouble = place(core, own)
  if not placed then return 1, place_trouble end
  for _, mode in ipairs({ "--stage", "--assemble" }) do
    local result, trouble = Child.run({ own, "--boot", root, seed, "--host-only", mode, target, records, output },
      { cwd = root, timeout_ns = Child.FOREVER })
    if result == nil then return 1, tostring(trouble) end
    if not result.ok then
      local status = SeededBoot.failed_status(mode, result.code)
      if status == SeededBoot.refused then return status, "" end
      return status, "the bridge's " .. mode .. " ended with " .. tostring(result.code)
    end
  end
  return 0, ""
end

function SeededBoot.main(argv: {string}): integer
  local root, output, manifest = argv[1], argv[2], argv[3]
  if root == nil or output == nil or manifest == nil then
    say("usage: internal/build/seeded_boot.tl <root> <output> <patched manifest>")
    return 2
  end
  local plan, refused = SeededBoot.plan(Env.get("COSMIC_BOOT_SEED") or "")
  if plan == nil then
    if refused ~= "" then say(refused) end
    return 4
  end
  for _, name in ipairs({ "COSMIC_BOOTSTRAP", "COSMIC_ZIG", "ZIG_LIB_DIR" }) do
    if (Env.get(name) or "") ~= "" then return 4 end
  end
  local target = host_target()
  if target == nil then
    say("no release carries a core for this host")
    return 4
  end
  local work, work_trouble = Fs.mkdtemp("cosmic-seeded-boot-")
  if work == nil then
    say(tostring(work_trouble))
    return 4
  end
  local found, why = matching_core(root, work, plan)
  local status = 4
  if found == nil then
    say("not taking the pinned release's core (" .. why .. "); building the core with zig")
  else
    say("the tree's C is that of " .. found.named .. ": taking its core, with no zig")
    local trouble: string
    status, trouble = boot(root, output, manifest, found.core, target, work)
    if status == SeededBoot.refused then
      say("the tree's checker refused it, as said above; a boot with zig would refuse it too, so none is run")
    elseif status ~= 0 then
      say(trouble .. "; building with zig, unless a source moved meanwhile")
    end
  end
  local _, _ = Fs.remove_tree(work)
  return status
end

return SeededBoot
