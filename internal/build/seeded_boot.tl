--- A boot from a core a release already carries, with no zig: what
--- [`bin/zig`] tries first for `bin/zig build boot`, run standalone on the
--- bootstrap cosmic as internal/build/zig.tl runs internal/build/patch.tl.
---
---     cosmic --standalone internal/build/seeded_boot.tl <root> <output> <patched manifest>
---
--- A core is a function of the C it is built from and of nothing else of
--- the tree, and a release's core is the bytes zig builds here from the
--- same C. So where the tree's C is the C of the release
--- internal/ci/cosmic-driver.pin names, the boot takes that release's core for the
--- host and runs the bridge on it ([`internal/build/boot.tl`]'s `--stage` and `--assemble`), as
--- build.zig does once zig has built one. The fetch of zig and every
--- compile of C are skipped: 108 s of a cold boot's 237 s on a four-core
--- host.
---
--- That release runs this script, so its core is the one this process
--- runs on. The checkout names its commit, the pin's first line, and its
--- digest, which [`bin/cosmic-bootstrap`] holds it to. No other release is
--- tried: nothing but its own SHA256SUMS would vouch for it.
---
--- Git settles whether the tree's C is the release's: the files the
--- release's commit holds under `c_inputs` are the files the index holds
--- there, by mode and contents; the working tree is the index there; and
--- no file there is untracked. internal/build/zig.tl runs this again where a
--- source moved while it ran, so the C asked of is the C the boot ends
--- with. A commit the checkout lacks is fetched, without its files, into a
--- repository of this run's own: the checkout's is read and never written.
--- A tree that is no git checkout, a commit that cannot be had, or C that
--- differs, is no match, and [`bin/zig`] builds the core.
---
--- A zig the caller names (COSMIC_ZIG, ZIG_LIB_DIR) or a bootstrap cosmic
--- standing in for the pinned one (COSMIC_BOOTSTRAP) is no match either:
--- the first asks for that zig's core, and the second's core is not the
--- pin's.
---
--- COSMIC_BOOT_SEED=pin keeps to the commits the checkout has, and asks
--- the network nothing; `0` turns the seeded boot off. Any other value is
--- refused, and zig builds the core ([`SeededBoot.plan`]).
---
--- It exits 0 where the tree is booted, 4 where the release's core is
--- not the tree's (the build directory as it was), and 1 where a boot it began
--- failed.

-- TODO: run the two checks of the core's C a zig boot runs (build.zig's
-- strnlen-check and environment-check) and install the host's
-- cosmic-unzstd, on a boot that takes a release's core: today it skips
-- them, the core being bytes CI ran them on, and a stub an earlier zig
-- boot installed stays as it was. It waits on the release carrying the
-- stub where a script can take it, as it carries the core.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local record SeededBoot
  --- What a boot asks of the network.
  record Plan
    --- The pinned release's commit is not fetched where the checkout
    --- lacks it.
    offline: boolean
  end
  listed: function(text: string): string
  --- The plan COSMIC_BOOT_SEED's value `mode` asks for: unset or empty,
  --- the pinned release; `pin`, the same with no network. nil and "" for
  --- `0`, which builds the core with zig, and nil and a complaint for any
  --- other value.
  plan: function(mode: string): Plan?, string
  mut vendored: {string}
  mut c_inputs: {string}
  mut refused: integer
  failed_status: function(mode: string, code?: integer): integer
  mut records: string
end

--- What a core's bytes are built from, as paths of the tree: the core's
--- own sources (but its Teal, which `listed` leaves out), the build script
--- and the zig it names, the vendored trees, and the patch records and
--- what applies them.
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

--- The target of this host among `records`, or nil.
local function host_target(): string?
  local name, _ = sys.uname()
  if name == nil then return nil end
  for line in SeededBoot.records:gmatch("[^\n]+") do
    local target, os, arch = line:match("^%d+\t%d+\t[^\t]+\t([^\t]+)\t([^\t]+)\t([^\t]+)$")
    if os == name.sysname and arch == name.machine then return target end
  end
  return nil
end

--- Runs git in the repository at `directory` with `words`, held to a
--- minute and never asking a person: its result, or nil where it cannot
--- start.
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

--- The files `text` lists, a line each of its mode, the name of its
--- contents and its path, sorted, whichever of git's two listings it is:
--- `ls-tree -r` (`<mode> blob <name>\t<path>`) or `ls-files -s`
--- (`<mode> <name> <stage>\t<path>`). The core's Teal is left out: no
--- core is built from it.
function SeededBoot.listed(text: string): string
  local lines: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local mode, name, path = line:match("^(%d+) blob (%x+)\t(.+)$")
    if mode == nil then mode, name, path = line:match("^(%d+) (%x+) %d+\t(.+)$") end
    if mode ~= nil and name ~= nil and path ~= nil and
        not (path:sub(1, 5) == "core/" and path:sub(-3) == ".tl") then
      lines[#lines + 1] = mode .. " " .. name .. " " .. path
    end
  end
  table.sort(lines)
  return table.concat(lines, "\n")
end

--- `words` with each of `c_inputs` after them.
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

--- Whether the working tree at `root` holds the C of `commit`: "" where it
--- does, else why not. A commit the checkout lacks is fetched into a
--- repository under `work`, unless `offline`.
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

--- The core this process runs on, where it was started from a portable
--- artifact ([`Proc.relaunch`]).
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

--- The pinned release's core, where it is the tree's, or nil and why not.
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

--- Copies the file at `from` to `to`, runnable.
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

--- The exit status of a seeded boot whose stage the tree's checker refused (internal/build/boot.tl exits
--- [`exit_status.uncompiled`], 4, for it): a boot with zig runs the same checker on the same C, so it would
--- refuse the tree alike, having said why once already. internal/build/zig.tl takes it as the boot's end.
SeededBoot.refused = 3

--- The status of a seeded boot whose bridge step `mode` (`--stage` or `--assemble`) exited `code`, not 0:
--- [`SeededBoot.refused`] for a stage that exited 4, which is the tree's refusal; 1, a failure zig may mend, for any other.
function SeededBoot.failed_status(mode: string, code?: integer): integer
  if mode == "--stage" and code == 4 then return SeededBoot.refused end
  return 1
end

--- Boots the tree at `root` into `output` on `core`: the exit status of
--- [`SeededBoot.main`] for it, 0 where it booted, [`SeededBoot.refused`] where
--- the tree's checker refused the stage (which said why), else 1 and why.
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
