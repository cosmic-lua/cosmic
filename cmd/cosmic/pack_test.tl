--- `cosmic pack`: a portable program loses its launcher and gets it back,
--- byte for byte, and cores are chosen ([`cmd.cosmic.pack`],
--- [`artifact.host_of`], [`artifact.portable_of`]). The programs here are
--- made of stand-in cores, compressed by the real zstd, beside one made of
--- this tool's own prefix, whose host program the kernel runs.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local artifact = require("internal.build.artifact")
local embed = require("internal.build.embed")
local wasm_core_fixture = require("internal.build.wasm_core_fixture")
local wasm_program = require("internal.build.wasm_program")
local invoke = require("cmd.cosmic.invoke")
local layout = require("internal.cosmic.artifact_layout")
local pack = require("cmd.cosmic.pack")

--- The worker reads its own prefix and database; the host program it writes runs,
--- and a portable one, whose launcher is a shell script (`system`).
Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "internal/build", letters = "r" }, { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" },
    { path = "vendor/cacert/certdata.txt", letters = "r" } },
}

local records = table.concat({
  "1\t1\trelease\tx86\tLinux\tx86_64",
  "2\t1\trelease\tarm\tLinux\taarch64",
  "3\t1\trelease\tmac\tDarwin\tarm64",
  "32\t1\trelease\twasm\twasi\twasm32",
}, "\n") .. "\n"

-- Text zstd compresses to other bytes at other levels, unlike a run of one word.
local x86 = (function(): string
  local words: mut {string} = {}
  for i = 1, 3000 do
    words[#words + 1] = Hash.hex_sha256(tostring(i)):sub(1, 9) .. " x86 core "
  end
  return table.concat(words)
end)()
local arm = string.rep("ELF-arm core ", 2000)
local mac_core = string.rep("MACHO core ", 1000)
local cores: {string:string} = { x86 = x86, arm = arm, mac = mac_core, wasm = wasm_core_fixture.core() }

local compress, decode = embed.zstd_frame, embed.zstd_expand

--- A portable program of the stand-in cores, each stored compressed beside a stub.
local function portable_program(): string
  local prefix = assert(artifact.prefix(records, cores, nil, {
    stubs = { x86 = "STUB-x86", arm = "STUB-arm", mac = "STUB-mac" },
    compress = compress,
  }))
  return (assert(artifact.program(prefix, "SQLite format 3\0" .. string.rep("d", 4080))))
end

--- The lines `pack` prints, as "name state" pairs.
local function states(bytes: string): string
  local out: mut {string} = {}
  for _, part in ipairs((assert(artifact.parts(bytes)))) do
    out[#out + 1] = part.name .. " " .. part.state
  end
  return table.concat(out, ", ")
end

local function test_a_host_program_keeps_the_rest_and_gives_the_portable_one_back()
  local portable = portable_program()
  assert(states(portable) == "launcher runs, linux-x86_64 carried, linux-aarch64 carried, macos-arm64 carried, wasi-wasm32 carried",
    states(portable))
  local host = assert(pack.repack(portable, {}, { "launcher" }, "linux-aarch64"))
  assert(host.bytes:sub(1, #arm) == arm, "the host core starts the file")
  assert(states(host.bytes) == "launcher kept, linux-x86_64 kept, linux-aarch64 runs, macos-arm64 kept, wasi-wasm32 kept",
    states(host.bytes))
  -- The host core is there once, raw: its frame is not kept.
  local frame = assert(compress(arm))
  assert(host.bytes:find(frame, 1, true) == nil, "the host core's frame is kept beside it")
  local back = assert(pack.repack(host.bytes, { "launcher" }, {}, nil))
  assert(back.bytes == portable, "the launcher added back is not the program it was made from")
  assert(back.said:find("byte for byte", 1, true) ~= nil, back.said)
end

local function test_arch_picks_the_core_that_runs()
  local portable = portable_program()
  local host = assert(pack.repack(portable, {}, { "launcher" }, "linux-aarch64", "macos-arm64"))
  assert(host.bytes:sub(1, #mac_core) == mac_core)
  assert(assert(pack.repack(host.bytes, { "launcher" }, {}, nil)).bytes == portable)
end

--- A program for wasm is written of a portable one, and of a host program that keeps its other cores, and is a wasm
--- module alone. No system runs one, so a portable program cannot carry that core alone.
local function test_arch_writes_a_wasm_program_of_a_built_one()
  local portable = portable_program()
  local made = assert(pack.repack(portable, {}, { "launcher" }, "linux-x86_64", "wasi-wasm32"))
  local database = assert(artifact.split(portable)).database
  assert(made.bytes == assert(wasm_program.program(wasm_core_fixture.core(), database)), "another module")
  assert(made.said:find("a wasm program", 1, true) ~= nil, made.said)
  local host = assert(pack.repack(portable, {}, { "launcher" }, "linux-x86_64"))
  assert(assert(pack.repack(host.bytes, {}, {}, nil, "wasi-wasm32")).bytes == made.bytes, "from a host program")
  local alone = assert(pack.repack(portable, {}, { "launcher", "linux-x86_64", "linux-aarch64", "macos-arm64" },
    "linux-x86_64", "wasi-wasm32"))
  assert(alone.bytes == made.bytes, "without the cores it does not keep")
  local fewer = assert(pack.repack(portable, {}, { "wasi-wasm32" }, "linux-x86_64"))
  -- A tool without it still carries every core a system runs, so what it builds is portable.
  assert(not artifact.host_only(assert(artifact.split(fewer.bytes)).head), "a tool of the host's core alone")
  assert(artifact.host_only(assert(artifact.split(assert(pack.repack(portable, {}, { "macos-arm64" },
    "linux-x86_64")).bytes)).head), "a tool with every core")
  local none, why = pack.repack(fewer.bytes, {}, { "launcher" }, nil, "wasi-wasm32")
  assert(none == nil and why:find("--rebase", 1, true) ~= nil, why)
end

local function test_a_core_left_out_is_a_placeholder()
  local portable = portable_program()
  local linux = assert(pack.repack(portable, {}, { "macos-arm64" }, "linux-x86_64"))
  assert(states(linux.bytes) == "launcher runs, linux-x86_64 carried, linux-aarch64 carried, macos-arm64 placeholder, wasi-wasm32 carried",
    states(linux.bytes))
  -- Each core it carries is the one it was given; the one left out says why it is not there.
  local split = assert(artifact.split(linux.bytes))
  assert(assert(artifact.core_of(split.head, "linux-aarch64", decode)).bytes == arm)
  local none, why = artifact.core_of(split.head, "macos-arm64", decode)
  assert(none == nil and why:find("no core for macos-arm64: packed without this target", 1, true) ~= nil, why)
  -- A host program can leave cores out as it is written, and back.
  local host = assert(pack.repack(portable, {}, { "launcher", "linux-aarch64" }, "linux-x86_64"))
  assert(states(host.bytes) == "launcher kept, linux-x86_64 runs, linux-aarch64 placeholder, macos-arm64 kept, wasi-wasm32 kept",
    states(host.bytes))
  local back = assert(pack.repack(host.bytes, { "launcher" }, {}, nil))
  assert(states(back.bytes) == "launcher runs, linux-x86_64 carried, linux-aarch64 placeholder, macos-arm64 carried, wasi-wasm32 carried",
    states(back.bytes))
end

local function test_what_it_cannot_do_is_refused_by_name()
  local portable = portable_program()
  local none, why = pack.repack(portable, {}, { "launcher" }, nil)
  assert(none == nil and why:find("--arch", 1, true) ~= nil, why)
  none, why = pack.repack(portable, {}, { "linux-riscv64" }, "linux-x86_64")
  assert(none == nil and why:find("no part linux-riscv64", 1, true) ~= nil, why)
  none, why = pack.repack(portable, {}, { "launcher", "linux-x86_64" }, "linux-x86_64")
  assert(none == nil and why:find("leaves out", 1, true) ~= nil, why)
  none, why = pack.repack(portable, {}, { "linux-x86_64", "linux-aarch64", "macos-arm64" }, "linux-x86_64")
  assert(none == nil and why:find("no core", 1, true) ~= nil, why)
  local linux = assert(pack.repack(portable, {}, { "macos-arm64" }, "linux-x86_64"))
  none, why = pack.repack(linux.bytes, { "macos-arm64" }, {}, "linux-x86_64")
  assert(none == nil and why:find("--with takes only launcher", 1, true) ~= nil, why)
  none, why = pack.repack(portable, { "launcher" }, { "launcher" }, "linux-x86_64")
  assert(none == nil and why:find("in both --with and --without", 1, true) ~= nil, why)
  none, why = pack.repack(portable, {}, { "macos-arm64" }, "linux-x86_64", "linux-aarch64")
  assert(none == nil and why:find("keeps its launcher", 1, true) ~= nil, why)
  -- A host program that keeps nothing has no launcher to add back.
  local split = assert(artifact.split(portable))
  local bare = assert(artifact.host_program(assert(artifact.core_of(split.head, "linux-x86_64", decode)), split.database))
  none, why = pack.repack(bare, { "launcher" }, {}, nil)
  assert(none == nil and why:find("keeps no launcher", 1, true) ~= nil, why)
  -- A kept prefix changed after it was written is refused.
  local host = assert(pack.repack(portable, {}, { "launcher" }, "linux-x86_64")).bytes
  local at = assert(host:find("STUB-arm", 1, true))
  none, why = pack.repack(host:sub(1, at - 1) .. "X" .. host:sub(at + 1), { "launcher" }, {}, nil)
  assert(none == nil and why:find("digest", 1, true) ~= nil, why)
end

--- This tool's own prefix and database: its host program, which keeps the
--- launcher and the other cores, runs with no launcher, and gives back the
--- portable program byte for byte.
local function test_this_tool_loses_its_launcher_and_gets_it_back(tmp: string)
  local prefix = assert(artifact.trusted_prefix())
  local core = assert(artifact.trusted_core())
  local here = assert(artifact.system_of(prefix, core.target_id, core.configuration_id))
  local portable = assert(artifact.program(prefix, assert(Store.own_database())))
  local host = assert(pack.repack(portable, {}, { "launcher" }, here))
  assert(host.bytes:sub(1, #core.bytes) == core.bytes)
  assert(Fs.write(tmp .. "/host", host.bytes, 0x1ed))
  local r = assert(Child.run({ tmp .. "/host", "--version" },
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) }))
  assert(r.code == 0 and r.stdout == "cosmic " .. Hash.hex_sha256(host.bytes) .. "\n", (r.stdout or "") .. (r.stderr or ""))
  local back = assert(pack.repack(host.bytes, { "launcher" }, {}, nil))
  assert(back.bytes == portable, back.said)
end

--- A host program `pack` wrote keeps the prefix a portable program is made
--- of ([`artifact.kept_prefix`], which `cosmic build` reads from such a
--- tool), takes newer data and shows its bill of materials (`cosmic bom`), each
--- through its verb.
local function test_the_verb_refreshes_and_shows_a_host_program(tmp: string)
  local prefix = assert(artifact.trusted_prefix())
  local portable = assert(artifact.program(prefix, assert(Store.own_database())))
  assert(Fs.write(tmp .. "/p", portable, 0x1ed))
  local bundle = assert(Fs.absolute("vendor/cacert/certdata.txt"))
  local made = invoke.run({ "pack", tmp .. "/p", "-o", tmp .. "/h", "--without", "launcher", "--cacert", bundle },
    { cwd = tmp })
  assert(made.code == 0, made.stderr)
  local host = assert(Fs.read(tmp .. "/h"))
  assert(assert(artifact.split(host)).host)
  assert(artifact.kept_prefix(host, compress) == prefix, "the kept prefix is not the one it was cut from")
  local listed = invoke.run({ "bom", tmp .. "/h" }, { cwd = tmp })
  assert(listed.code == 0 and listed.stdout:find("\ncacert ", 1, true) ~= nil, listed.stdout .. listed.stderr)
  local shown = invoke.run({ "pack", tmp .. "/h" }, { cwd = tmp })
  assert(shown.code == 0 and shown.stdout:find("launcher       kept", 1, true) ~= nil, shown.stdout .. shown.stderr)
  local document = invoke.run({ "bom", "cyclonedx", tmp .. "/h" }, { cwd = tmp })
  assert(document.code == 0 and document.stdout:find('"name": "h"', 1, true) ~= nil and
      document.stdout:find('"name": "cacert"', 1, true) ~= nil, document.stdout:sub(1, 2000) .. document.stderr)
  local moved = invoke.run({ "pack", tmp .. "/h", "--bom", "list" }, { cwd = tmp })
  assert(moved.code == 2 and moved.stderr:find("`cosmic bom <list|licenses|cyclonedx> <file>`", 1, true) ~= nil,
    moved.stderr)
  -- A page takes the portable one, and nothing else with it.
  local of_host = invoke.run({ "pack", tmp .. "/h", "--page", tmp .. "/none" }, { cwd = tmp })
  assert(of_host.code ~= 0 and of_host.stderr:find("--with launcher", 1, true) ~= nil, of_host.stderr)
  local changed = invoke.run({ "pack", tmp .. "/p", "--page", tmp .. "/none", "--rebase" }, { cwd = tmp })
  assert(changed.code == 2 and changed.stderr:find("--page writes a folder", 1, true) ~= nil, changed.stderr)
  -- Standard output holds the binary alone; what refresh says goes to stderr.
  local piped = invoke.run({ "pack", tmp .. "/p", "-o", "-", "--cacert", bundle }, { cwd = tmp })
  assert(piped.code == 0 and piped.stdout:sub(1, 10) == "#!/bin/sh\n", piped.stderr)
  assert(not assert(artifact.split(piped.stdout)).host)
  -- The file it reads is never written, the bill of materials included.
  local same = invoke.run({ "bom", "cyclonedx", tmp .. "/h", "-o", tmp .. "/h" }, { cwd = tmp })
  assert(same.code == 5 and Fs.read(tmp .. "/h") == host, same.stderr)
  -- A command line wrong whatever the file is refused before it is read.
  local flags = invoke.run({ "pack", tmp .. "/none", "-o", tmp .. "/x", "--with", "linux-x86_64" }, { cwd = tmp })
  assert(flags.code == 2 and flags.stderr:find("--with takes only launcher", 1, true) ~= nil, flags.stderr)
end

--- A file with one changed byte in its database, or in a core or a stub
--- this system never runs, starts as before: `cosmic pack` and `cosmic bom`
--- refuse it by name, and write nothing.
local function test_a_damaged_file_is_not_copied(tmp: string)
  local portable = portable_program()
  assert(Fs.write(tmp .. "/whole", portable))
  local whole = invoke.run({ "pack", tmp .. "/whole" }, { cwd = tmp })
  assert(whole.code == 0, whole.stderr)
  local frame = assert(compress(mac_core))
  local places: {string:integer} = {
    database = #portable - 100,
    core = assert(portable:find(frame, 1, true)) + 20,
    stub = assert(portable:find("STUB-mac", 1, true)),
    launcher = assert(portable:find("cosmic_target_id=", 1, true)),
  }
  for name, at in pairs(places) do
    local file = tmp .. "/" .. name
    assert(Fs.write(file, portable:sub(1, at - 1) .. string.char(string.byte(portable, at)! ~ 1) .. portable:sub(at + 1)))
    for _, line in ipairs({ { "pack", file }, { "pack", file, "-o", tmp .. "/copy", "--without", "macos-arm64" },
        { "bom", file } }) do
      local r = invoke.run(line, { cwd = tmp })
      assert(r.code == 5 and r.stderr:find(name .. ": the file is damaged", 1, true) ~= nil,
        table.concat(line, " ") .. ": " .. tostring(r.code) .. " " .. r.stderr)
    end
    assert(not Fs.status(tmp .. "/copy")!.exists, "a damaged file was copied")
  end
end

--- `--rebase` copies the running cosmic's launcher, which no digest but the
--- whole file's covers: a cosmic with a damaged one still starts, and
--- refuses, where it would write the damage under a digest that names it.
local function test_a_damaged_cosmic_does_not_rebase(tmp: string)
  local prefix = assert(artifact.trusted_prefix())
  local tool = assert(artifact.program(prefix, assert(Store.own_database())))
  -- A message this start does not print.
  local at = assert(tool:find("fewer than two private descriptors", 1, true))
  assert(at < layout.shell_length, "the launcher does not hold it")
  assert(Fs.write(tmp .. "/cosmic", tool:sub(1, at - 1) .. "F" .. tool:sub(at + 1), 0x1ed))
  assert(Fs.write(tmp .. "/p", portable_program()))
  local r = assert(Child.run({ tmp .. "/cosmic", "pack", tmp .. "/p", "-o", tmp .. "/copy", "--rebase" },
    { cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) }))
  assert(r.code == 5 and (r.stderr or ""):find("this cosmic: the file is damaged", 1, true) ~= nil,
    tostring(r.code) .. " " .. (r.stderr or ""))
  assert(not Fs.status(tmp .. "/copy")!.exists)
end

--- A host program keeps running its own core unless --arch names another,
--- and is copied as it is where nothing changes.
local function test_a_host_program_keeps_its_own_core()
  local portable = portable_program()
  local mac = assert(pack.repack(portable, {}, { "launcher" }, "linux-x86_64", "macos-arm64")).bytes
  local fewer = assert(pack.repack(mac, {}, { "linux-aarch64" }, "linux-x86_64"))
  assert(fewer.bytes:sub(1, #mac) ~= mac and fewer.bytes:sub(1, #mac_core) == mac_core, "not the macOS core")
  assert(states(fewer.bytes) == "launcher kept, linux-x86_64 kept, linux-aarch64 placeholder, macos-arm64 runs, wasi-wasm32 kept",
    states(fewer.bytes))
  local same = assert(pack.repack(mac, {}, { "launcher" }, "linux-x86_64"))
  assert(same.bytes == mac, same.said)
  local moved = assert(pack.repack(mac, {}, {}, "linux-x86_64", "linux-aarch64"))
  assert(moved.bytes:sub(1, #arm) == arm)
  assert(assert(pack.repack(moved.bytes, { "launcher" }, {}, nil)).bytes == portable)
end

--- A kept range changed after it was written, under a digest written anew
--- for the whole kept prefix, is still refused: each range is checked
--- against its own entry before it is copied.
local function test_a_kept_range_is_checked_against_its_entry()
  local portable = portable_program()
  local host = assert(pack.repack(portable, {}, { "launcher" }, "linux-x86_64")).bytes
  local parts = assert(artifact.host_parts(host))
  local kept = assert(parts.kept)
  local at = assert(kept:find("STUB-arm", 1, true))
  local forged = kept:sub(1, at - 1) .. "X" .. kept:sub(at + 1)
  local rewritten = assert(layout.host_program(parts.core, parts.database, Hash.sha256, forged))
  local none, why = artifact.portable_of(rewritten, compress)
  assert(none == nil and why:find("does not match its digest", 1, true) ~= nil, why)
  local no_prefix, prefix_why = artifact.kept_prefix(rewritten, compress)
  assert(no_prefix == nil and prefix_why:find("digest", 1, true) ~= nil, prefix_why)
end

--- A host program whose core another cosmic compresses to other bytes
--- gives a portable program laid out again, each core still the one it
--- was given; one leaving its own core out never compresses it.
local function test_a_host_core_compressed_otherwise_is_laid_out_again()
  local portable = portable_program()
  local host = assert(pack.repack(portable, {}, { "launcher" }, "linux-x86_64")).bytes
  local function fast(core: string): string?, string
    local frame, why = Compress.encode("zstd", core, { level = 1 })
    if frame == nil then return nil, tostring(why) end
    return frame, ""
  end
  local made = assert(artifact.portable_of(host, fast))
  assert(not made.identical and made.bytes ~= portable)
  local split = assert(artifact.split(made.bytes))
  for name, core in pairs({ ["linux-x86_64"] = x86, ["linux-aarch64"] = arm, ["macos-arm64"] = mac_core }) do
    assert(assert(artifact.core_of(split.head, name, decode)).bytes == core, name)
  end
  local function never(_: string): string?, string
    return nil, "compressed a core it leaves out"
  end
  local without = assert(artifact.portable_of(host, never, { "linux-aarch64", "macos-arm64" }))
  assert(states(without.bytes) == "launcher runs, linux-x86_64 placeholder, linux-aarch64 carried, macos-arm64 carried, wasi-wasm32 placeholder",
    states(without.bytes))
end

--- A portable program of the stand-in cores and a database whose main module loads `near`, which loads `nearer`, and
--- requires `far` in a function. `wide` is what nothing requires.
local function paged_program(tmp: string): string
  local db = assert(Sqlite.open(tmp .. "/made.db", { writable = true }))
  assert(db:exec([[CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID;
    CREATE TABLE modules (path TEXT PRIMARY KEY NOT NULL, file TEXT NOT NULL, kind TEXT NOT NULL, source_hash BLOB NOT NULL,
      key BLOB NOT NULL, bytecode BLOB NOT NULL, tests TEXT NOT NULL, source BLOB NOT NULL);
    CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL, PRIMARY KEY (path, requires)) WITHOUT ROWID;
    INSERT INTO meta VALUES ('main', 'main');
    INSERT INTO imports VALUES ('near', 'wide'), ('main', 'near'), ('main', 'far'), ('main', 'erased'), ('near', 'nearer')]]))
  local sources: {string:string} = {
    main = 'local Near = require("near")\nlocal type Erased = require("erased")\nlocal function f()\n  return require("far")\nend\n',
    near = "--- `require('wide')` is no code.\nlocal Nearer =\n  require 'nearer'\n",
  }
  for _, name in ipairs({ "erased", "far", "main", "near", "nearer", "wide" }) do
    local source = sources[name] or "return 1\n"
    assert(db:run("INSERT INTO modules VALUES (?1, ?1, 'module', x'00', x'00', ?2, '', ?3)", { { text = name },
      { blob = ("<%s>"):format(name):rep(300000 // (#name + 2)) }, { blob = Compress.encode("raw", source) } }))
  end
  assert(db:close())
  local prefix = assert(artifact.prefix(records, cores, nil, {
    stubs = { x86 = "STUB-x86", arm = "STUB-arm", mac = "STUB-mac" },
    compress = compress,
  }))
  return (assert(artifact.program(prefix, assert(Fs.read(tmp .. "/made.db")))))
end

--- The parts that a start waits for, of the page in the folder `dir`, and all of them.
local function parts_of(dir: string): string, string
  local index = assert(Json.decode_object(assert(Fs.read(dir .. "/program/index.json"))))
  local start = assert(Json.integer_of(index["start"]))
  local parts: mut {string} = {}
  for i = 1, #assert(Fs.list(dir .. "/program")) - 1 do
    parts[i] = assert(Fs.read(("%s/program/%d.wasm"):format(dir, i - 1)))
  end
  return table.concat(parts, "", 1, start), table.concat(parts)
end

--- A page gets the core for wasm, the database in parts and the scripts, and a program without that core gives none.
local function test_a_page_gets_what_it_runs_the_program_from(tmp: string)
  local portable = paged_program(tmp)
  assert(Fs.mkdirs(tmp .. "/site/program"))
  assert(Fs.write(tmp .. "/site/program/99.wasm", "of an earlier program"))
  assert(Fs.write(tmp .. "/site/program/main.tl", "not of cosmic's"))
  assert(pack.page(portable, tmp .. "/site", {}))
  local split = assert(artifact.split(portable))
  assert(Fs.status(tmp .. "/site/program/main.tl")!.exists and not Fs.status(tmp .. "/site/program/99.wasm")!.exists)
  assert(Fs.remove(tmp .. "/site/program/main.tl"))
  local start, all = parts_of(tmp .. "/site")
  assert(Fs.read(tmp .. "/site/launcher.bin") == split.head and #all == #split.database)
  for name, wanted in pairs({ main = true, near = true, nearer = true, far = false, erased = false, wide = false }) do
    -- What fills the last part of a start is of the modules that follow: `far` has more than that.
    local at = ("<%s>"):format(name)
    local _, count = start:gsub(at, at)
    local whole = 300000 // #at
    assert((count > (whole * 9) // 10) == wanted, ("%s: %d of %d"):format(name, count, whole))
  end
  assert(assert(all:find("<far><far>", 1, true)) < assert(all:find("<wide><wide>", 1, true)), "what a function requires follows")
  assert(Fs.read(tmp .. "/site/core.wasm") == assert(artifact.core_of(split.head, "wasi-wasm32", decode)).bytes)
  assert(assert(Fs.read(tmp .. "/site/host.mjs")):find("export class Host", 1, true) ~= nil)
  assert(Fs.write(tmp .. "/p", portable))
  local ran = invoke.run({ "pack", tmp .. "/p", "--page", tmp .. "/again", "--first", "wide" }, { cwd = tmp })
  assert(ran.code == 0 and Fs.read(tmp .. "/again/launcher.bin") == split.head, ran.stderr)
  assert((parts_of(tmp .. "/again")):find("<wide><wide>", 1, true) ~= nil, "a module of --first is not in a start")
  assert(assert(Fs.read(tmp .. "/again/worker_http.mjs")):find("export class Incoming", 1, true) ~= nil)
  assert(assert(Fs.read(tmp .. "/again/passkey.mjs")):find("export async function askPasskey", 1, true) ~= nil)
  assert(assert(Fs.read(tmp .. "/again/keys.mjs")):find("export class Keys", 1, true) ~= nil)
  assert(assert(Fs.read(tmp .. "/again/disk.mjs")):find("export class Disk", 1, true) ~= nil)
  -- An app has the site's own files beside those of cosmic, and lists what a server gives.
  assert(Fs.mkdirs(tmp .. "/app/css"))
  assert(Fs.write(tmp .. "/app/css/a b.css", "p {}"))
  assert(Fs.write(tmp .. "/app/worker.js", "// the site's own"))
  assert(Fs.write(tmp .. "/app/_headers", "of the web host"))
  assert(Fs.write(tmp .. "/a<b", portable))
  for _ = 1, 2 do
    local made = invoke.run({ "pack", tmp .. "/a<b", "--page", tmp .. "/app", "--app" }, { cwd = tmp })
    assert(made.code == 0, made.stderr)
    local listed = assert(Json.decode_object(assert(Fs.read(tmp .. "/app/files.json"))))
    for _, name in ipairs({ "app.webmanifest", "core.wasm", "css/a b.css", "host.mjs", "icon.svg", "index.html", "program/0.wasm", "program/index.json",
        "worker.js" }) do
      assert(listed[name] == Hash.hex_sha256(assert(Fs.read(tmp .. "/app/" .. name))), name)
    end
    for _, name in ipairs({ "files.json", "offline.js", "launcher.bin", "_headers" }) do
      assert(listed[name] == nil, name)
    end
  end
  assert(Fs.read(tmp .. "/app/worker.js") == "// the site's own")
  assert(assert(Fs.read(tmp .. "/app/offline.js")):find("addEventListener('fetch'", 1, true) ~= nil)
  assert(assert(Fs.read(tmp .. "/app/index.html")):find("<title>a&lt;b</title>", 1, true) ~= nil)
  assert(assert(Json.decode_object(assert(Fs.read(tmp .. "/app/app.webmanifest"))))["name"] == "a<b")
  -- What an app does not keep stays in its folder, and is not in the list.
  assert(Fs.write(tmp .. "/app/css.html", "<p>"))
  assert(Fs.mkdirs(tmp .. "/app/fonts"))
  assert(Fs.write(tmp .. "/app/fonts/a.ttf", "a"))
  assert(Fs.write(tmp .. "/app/fonts/b.ttf", "b"))
  local lighter = invoke.run({ "pack", tmp .. "/p", "--page", tmp .. "/app", "--app", "--online", "css/, css/a b.css,fonts/a.ttf" }, { cwd = tmp })
  assert(lighter.code == 0, lighter.stderr)
  local fewer_files = assert(Json.decode_object(assert(Fs.read(tmp .. "/app/files.json"))))
  assert(fewer_files["css/a b.css"] == nil and fewer_files["fonts/a.ttf"] == nil)
  assert(fewer_files["css.html"] ~= nil and fewer_files["fonts/b.ttf"] ~= nil)
  assert(assert(Fs.status(tmp .. "/app/css/a b.css")).exists)
  for _, name in ipairs({ "none", "/css", "css/../fonts" }) do
    local missing = invoke.run({ "pack", tmp .. "/p", "--page", tmp .. "/app", "--app", "--online", "css," .. name }, { cwd = tmp })
    assert(missing.code == 5 and missing.stderr:find("has no " .. name .. " to leave out", 1, true) ~= nil, missing.stderr)
  end
  local empty = invoke.run({ "pack", tmp .. "/p", "--page", tmp .. "/app", "--app", "--online", "," }, { cwd = tmp })
  assert(empty.code == 2 and empty.stderr:find("no file or folder", 1, true) ~= nil, empty.stderr)
  local appless = invoke.run({ "pack", tmp .. "/p", "--page", tmp .. "/app", "--online", "css" }, { cwd = tmp })
  assert(appless.code == 2 and appless.stderr:find("goes with --app", 1, true) ~= nil, appless.stderr)
  local pageless = invoke.run({ "pack", tmp .. "/p", "--app" }, { cwd = tmp })
  assert(pageless.code == 2 and pageless.stderr:find("goes with --page", 1, true) ~= nil, pageless.stderr)
  local unknown = invoke.run({ "pack", tmp .. "/p", "--page", tmp .. "/again", "--first", "none" }, { cwd = tmp })
  assert(unknown.code == 5 and unknown.stderr:find("no module none", 1, true) ~= nil, unknown.stderr)
  local alone = invoke.run({ "pack", tmp .. "/p", "--first", "wide" }, { cwd = tmp })
  assert(alone.code == 2 and alone.stderr:find("goes with --page", 1, true) ~= nil, alone.stderr)
  local fewer = assert(pack.repack(portable, {}, { "wasi-wasm32" }, "linux-x86_64")).bytes
  local none, why = pack.page(fewer, tmp .. "/none", {})
  assert(none == nil and why ~= "", why)
end
