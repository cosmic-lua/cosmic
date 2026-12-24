--- Fuzz properties for the portable launcher ([`internal.build.launcher`]):
--- what it reads of its own header, and the core it takes from the cache.
--- The header names where a core lies, how long it is and its digest, and
--- a download can damage either; a cache leaf outlives the launcher that
--- filled it. The launcher runs the core its header names the digest of, or
--- refuses by name, and never runs other bytes. Not drawn, since startup
--- and not the launcher answers for it: an entry written over and dated
--- back to before its stamp, which a warm start runs.
--- What startup then checks of the manifest is
--- internal/build/locator_fuzz_test.tl's.
---
--- The core here is a shell script padded past one block, so a run says
--- which bytes ran, and each input costs the launcher's own processes
--- alone. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

-- TODO: hold macOS's launcher to these, and drop `os:linux` below, once a
-- macOS worker runs core/launcher_cache_warm_test.tl's tests: the stamp
-- and the leaf under HOME are written here as Linux's launcher reads them.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Hash = require("cosmic.hash")
local launcher = require("internal.build.launcher")
local support = require("internal.build.test_support_fixture")
local sys = require("cosmic.sys")
local Number = require("cosmic.number")
local Test = require("cosmic.test")

--- The host's shell and the programs the launcher runs, which
--- internal/build/launcher_test.tl holds to the launcher's text.
Test.policy{
  grants = {
    { path = "/bin/sh", letters = "r" }, { path = "/usr/bin/sh", letters = "r" },
    { path = "/bin/uname", letters = "r" }, { path = "/usr/bin/uname", letters = "r" },
    { path = "/bin/mkdir", letters = "r" }, { path = "/usr/bin/mkdir", letters = "r" },
    { path = "/bin/stat", letters = "r" }, { path = "/usr/bin/stat", letters = "r" },
    { path = "/bin/mktemp", letters = "r" }, { path = "/usr/bin/mktemp", letters = "r" },
    { path = "/bin/head", letters = "r" }, { path = "/usr/bin/head", letters = "r" },
    { path = "/bin/rm", letters = "r" }, { path = "/usr/bin/rm", letters = "r" },
    { path = "/bin/dd", letters = "r" }, { path = "/usr/bin/dd", letters = "r" },
    { path = "/bin/chmod", letters = "r" }, { path = "/usr/bin/chmod", letters = "r" },
    { path = "/bin/id", letters = "r" }, { path = "/usr/bin/id", letters = "r" },
    { path = "/bin/ln", letters = "r" }, { path = "/usr/bin/ln", letters = "r" },
    { path = "/bin/rmdir", letters = "r" }, { path = "/usr/bin/rmdir", letters = "r" },
    { path = "/bin/sha256sum", letters = "r" }, { path = "/usr/bin/sha256sum", letters = "r" },
  },
  requires = { "os:linux" },
}

local BLOCK <const> = 16384

--- Says too where the launcher told it that its bytes were hashed.
local CORE <const> = "#!/bin/sh\necho core${COSMIC_PORTABLE_CORE_HASHED:+ hashed}\n#" .. string.rep("x", 20000) .. "\n"

--- A program no launch may run, as long as the core, so its size does not give it away.
local OTHER <const> = "#!/bin/sh\necho other\n#" .. string.rep("x", #CORE - 23) .. "\n"

--- A program put over the stub or the core, which leaves a file in the
--- cache if it is ever run from there.
local MARK <const> = "#!/bin/sh\n: > \"$0.ran\"\n"

--- Where the artifact holds its decoder stub and its core, in blocks.
local STUB_AT <const>, CORE_AT <const> = 1, 3

--- Stands in for the decoder stub: gives the core only where the launcher
--- names it as the header does.
local STUB <const> = ("#!/bin/sh\n[ \"$2 $3 $4\" = '%d %d %d' ] || exit 3\nprintf %%s '%s'\n"):format(
  CORE_AT * BLOCK, #CORE, #CORE, CORE)

--- The fields of a header's arm, by name, in the order it sets them.
local FIELDS <const>: {string} = { "offset", "block", "stored", "length", "sha256", "stub_block", "stub_length",
  "stub_sha256" }

--- What each field holds in a header no one damaged; `packed` where a stub decodes the core.
local function true_fields(packed: boolean): {string}
  local size = tostring(#CORE)
  return { tostring(CORE_AT * BLOCK), tostring(CORE_AT), size, size, Hash.hex_sha256(CORE),
    if packed then tostring(STUB_AT) else "" end,
    if packed then tostring(#STUB) else "" end,
    if packed then Hash.hex_sha256(STUB) else "" end }
end

--- The launcher with `fields` in its arm, at the length every header has.
local function header(fields: {string}): string
  local set: mut {string} = {}
  for i, name in ipairs(FIELDS) do
    set[#set + 1] = "cosmic_" .. name .. "=" .. support.nth(fields, i)
  end
  local arms: mut {string} = {}
  for id, machine in ipairs({ "x86_64", "aarch64" }) do
    arms[#arms + 1] = ("  'Linux %s') cosmic_os=Linux; cosmic_target_id=%d; cosmic_configuration_id=1; %s ;;"):format(
      machine, id, table.concat(set, "; "))
  end
  local text = launcher.render(table.concat(arms, "\n"), false)
  return text .. "#" .. string.rep(" ", BLOCK - #text - 2) .. "\n"
end

--- `text` filled up to whole blocks.
local function aligned(text: string, blocks: integer): string
  return text .. string.rep("\0", blocks * BLOCK - #text)
end

--- What follows the header: the stub, the core, and a database's first bytes.
local PAYLOAD <const> = aligned(STUB, CORE_AT - STUB_AT) .. aligned(CORE, 2) .. "SQLite format 3\0"

--- How a launch ended: the core ran, told that the launcher had hashed it or not, or the launcher refused.
local enum Ended
  "ran"
  "ran hashed"
  "refused"
end

--- Runs `program` with `env`, and returns how it ended, or nil and what it did that no launch may.
local function launch(program: string, env: {string:string}): Ended?, string
  local r, trouble = Child.run({ "/bin/sh", program }, { env = env, stdin = "null", stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(5) })
  if r == nil then return nil, "run: " .. tostring(trouble) end
  if r.timed_out then return nil, "hung past 5 s" end
  local said = r.stderr or ""
  if r.ok and r.stdout == "core\n" then return "ran", said end
  if r.ok and r.stdout == "core hashed\n" then return "ran hashed", said end
  if r.code == 126 and r.stdout == "" and ("\n" .. said):find("\ncosmic portable: [^\n]+\n$") ~= nil then
    return "refused", said
  end
  return nil, ("exit %s, signal %s, stdout %s: %s"):format(tostring(r.code), tostring(r.signal),
    tostring(r.stdout), said)
end

--- A file the launcher left in `leaf` that is no entry and no stamp, unless `kept` names it; nil for none.
local function left_behind(leaf: string, kept: string): string?
  for _, name in ipairs(Fs.list(leaf) or {}) do
    if name:sub(1, 5) ~= "core-" and name:sub(1, 10) ~= ".verified-" and name ~= kept then
      return name
    end
  end
  return nil
end

--- A value a field is most likely mishandled at: of a number, one near it or at an end of its range; of a
--- digest, another's; of either, nothing. The digest of no bytes is not
--- drawn: beside a length of 0 it names an empty core, which runs and
--- says nothing.
local function damaged(src: Fuzz.Source, field: string, value: string): string
  if field:find("sha256", 1, true) ~= nil then
    return Fuzz.pick(src, { "", "0", string.rep("0", 64), Hash.hex_sha256(OTHER), Hash.hex_sha256(CORE),
      Hash.hex_sha256(STUB) })
  end
  if src:int(0, 7) == 0 then return "" end
  local near = math.tointeger(tonumber(value)) or 0
  return tostring(Fuzz.pick(src, { 0, 1, -1, Number.wrapping_sub(near, 1), Number.wrapping_add(near, 1),
    Number.wrapping_add(near, BLOCK), near << 1, 0x7fffffff, 0xffffffff,
    0x100000000, math.maxinteger, math.mininteger }))
end

local function gen_header(src: Fuzz.Source): string
  local fields: mut {string} = { table.unpack(true_fields(src:int(0, 1) == 1)) }
  local bytes: mut {string} = {}
  local cut = #PAYLOAD
  local edits = 0
  while Fuzz.more(src, edits, 3) do
    edits = edits + 1
    local what = src:int(1, 5)
    if what <= 2 then
      local i = src:int(1, #FIELDS)
      local value = damaged(src, support.nth(FIELDS, i), support.nth(fields, i))
      if fields[i] ~= nil then fields[i] = value end
    elseif what <= 4 then
      -- Of the stub or of the core: another program over its start, or a byte anywhere in it.
      local start = Fuzz.pick(src, { 0, (CORE_AT - STUB_AT) * BLOCK })
      local over = src:int(0, 1) == 0
      local at = start + (if over then 1 else src:int(1, #CORE) end)
      bytes[#bytes + 1] = string.pack("<I4s1", at, if over then MARK else string.char(src:int(0, 255)) end)
    else
      cut = Fuzz.pick(src, { 0, 1, BLOCK, (CORE_AT - STUB_AT) * BLOCK, src:int(0, #PAYLOAD) })
    end
  end
  return Fuzz.pack({ table.concat(fields, "\n"), table.concat(bytes), tostring(cut) })
end

--- What an input of the property below says.
local record Artifact
  fields: {string}
  payload: string
end

local function artifact_of(input: string): Artifact
  local parts = Fuzz.unpack(input)
  local fields: mut {string} = {}
  for field in (support.nth(parts, 1) .. "\n"):gmatch("([^\n]*)\n") do
    fields[#fields + 1] = field
  end
  local payload, bytes = PAYLOAD, support.nth(parts, 2)
  local next_at = 1
  while next_at <= #bytes do
    local at: integer
    local over: string
    at, over, next_at = string.unpack("<I4s1", bytes, next_at)
    payload = payload:sub(1, at - 1) .. over .. payload:sub(at + #over)
  end
  return { fields = fields, payload = payload:sub(1, math.tointeger(tonumber(parts[3])) or 0) }
end

--- The `length` bytes at `block` of a file of `payload` behind its header, where both are plain numbers.
local function range(payload: string, block: string, length: string): string?
  local at, size = math.tointeger(tonumber(block)), math.tointeger(tonumber(length))
  if at == nil or size == nil or at < 1 or size < 0 or at > (1 << 20) then return nil end
  local from = (at - 1) * BLOCK
  return payload:sub(from + 1, from + math.min(size, #payload))
end

--- Whether the launcher may run the core of `given`: its digest is the core's, and what it is made from is whole.
local function whole(given: Artifact): boolean
  local f = given.fields
  local function field(i: integer): string return support.nth(f, i) end
  if field(5) ~= Hash.hex_sha256(CORE) then return false end
  if field(7) == "" then return range(given.payload, field(2), field(4)) == CORE end
  return range(given.payload, field(6), field(7)) == STUB and field(8) == Hash.hex_sha256(STUB)
end

--- Whether damage missed all that the launcher reads of `given`: the bytes
--- are whole, and each field a start of this kind uses is the true one.
local function untouched(given: Artifact): boolean
  local packed = support.nth(given.fields, 7) ~= ""
  local wanted = true_fields(packed)
  for _, i in ipairs(if packed then { 1, 3, 4, 5, 6, 7, 8 } else { 2, 4, 5, 7 } end) do
    if given.fields[i] ~= wanted[i] then return false end
  end
  return whole(given)
end

local function fuzz_a_damaged_header_runs_the_core_it_names_or_none(tmp: string): Fuzz.Target
  local program = tmp .. "/program"
  local leaf = tmp .. "/cores"
  return Fuzz.target({
    name = "launcher header",
    cost = 5,
    gen = gen_header,
    check = function(input: string): boolean, string
      local given = artifact_of(input)
      assert(Fs.write(program, header(given.fields) .. given.payload))
      assert(Fs.remove_tree(leaf))
      local ended, said = launch(program, { PATH = "/usr/bin:/bin", COSMIC_PORTABLE_CACHE = leaf })
      if ended == nil then return false, said end
      Fuzz.label(ended)
      local stray = left_behind(leaf, "")
      if stray ~= nil then return false, "left " .. stray .. " in the cache: " .. said end
      if ended ~= "refused" and not whole(given) then
        return false, "ran a core its header does not name"
      end
      if ended == "refused" and untouched(given) then
        return false, "refused a whole artifact: " .. said
      end
      for _, name in ipairs(Fs.list(leaf) or {}) do
        if Fs.read(leaf .. "/" .. name) ~= CORE then
          return false, "cached other bytes than the core"
        end
      end
      return true, ""
    end,
    requires = { "ran hashed", "refused" },
  })
end

--- One thing done to a cache leaf that held the core and its stamp.
local enum Damage
  "rewrite the entry"
  "replace the entry"
  "remove the entry"
  "change the entry's mode"
  "link the entry elsewhere"
  "make the entry a directory"
  "fill the entry's directory"
  "remove the stamp"
  "garble the stamp"
  "link the stamp elsewhere"
  "make the stamp a directory"
  "leave a repair lock"
end

local DAMAGES <const>: {Damage} = {
  "rewrite the entry", "replace the entry", "remove the entry", "change the entry's mode",
  "link the entry elsewhere", "make the entry a directory", "fill the entry's directory", "remove the stamp",
  "garble the stamp", "link the stamp elsewhere", "make the stamp a directory", "leave a repair lock",
}

--- Those that leave other bytes to run in the entry's place.
local SWAPS <const>: {Damage} = { "rewrite the entry", "replace the entry", "link the entry elsewhere" }

--- The modes a leaf is left with: the launcher's own, the same with no
--- sticky bit, one its group can read, one its owner cannot write, one
--- its group can write and one anyone can.
local MODES <const>: {string} = { "1700", "0700", "0750", "0500", "0770", "1777" }

local function gen_cache(src: Fuzz.Source): string
  local fields: mut {string} = {
    -- Under HOME, where a warm start runs no program, or named.
    Fuzz.pick(src, { "home", "named" }),
    -- The launcher's own mode for half of the inputs, so the rest of the leaf is reached.
    if src:int(0, 1) == 0 then "1700" else Fuzz.pick(src, MODES) end,
  }
  local edits = 0
  while Fuzz.more(src, edits, 3) do
    edits = edits + 1
    -- Half of them put other bytes where the core was.
    local damage = Fuzz.pick(src, if src:int(0, 1) == 0 then SWAPS else DAMAGES end)
    fields[#fields + 1] = damage
    fields[#fields + 1] = if damage == "rewrite the entry" then
      Fuzz.pick(src, { OTHER, OTHER, "", CORE:sub(1, BLOCK), Fuzz.mutate(src, CORE, 3) })
      elseif damage == "garble the stamp" then
      Fuzz.pick(src, { "", "\n", "|||\n", Fuzz.bytes(src, 40) })
      elseif damage == "change the entry's mode" then
      Fuzz.pick(src, { "0700", "0555", "0400", "0777" })
      else
      ""
      end
  end
  return Fuzz.pack(fields)
end

--- An entry's name in the cache, as the launcher makes it for this host's core.
local function entry_name(): string
  local machine = assert(sys.uname()).machine
  return ("core-%d-1-%d-%s"):format(if machine == "x86_64" then 1 else 2 end, #CORE, Hash.hex_sha256(CORE))
end

--- Removes what is at `path`, of any kind.
local function clear(path: string)
  assert(Fs.remove_tree(path))
end

--- Fills `leaf` as a launch and the start after it leave it: the core,
--- and the stamp that says it was hashed. Both are dated in the past, as
--- a stamp is of an entry that has settled, so that damage is newer.
local function fill(leaf: string)
  local entry = leaf .. "/" .. entry_name()
  local stamp = leaf .. "/.verified-" .. entry_name()
  local long_ago = Clock.now_ns() // Clock.seconds(1) - 3600
  assert(Fs.mkdirs(leaf))
  assert(Fs.write(entry, CORE, 0x140))
  assert(Fs.chmod(entry, 0x140))
  assert(Fs.set_mtime(entry, long_ago))
  local there = assert(sys.lstat(entry))
  assert(Fs.write(stamp, ("%d|%d|%d|%d\n"):format(there.size, there.ino, there.mtime, there.ctime)))
  assert(Fs.set_mtime(stamp, long_ago + 60))
end

--- Does `damage` to the core's entry in `leaf` or to its stamp; `value` is
--- the bytes or the mode it leaves, `outside` a program elsewhere to link
--- to, `newer` a file elsewhere dated after every entry.
--- The stamp keeps its date: only startup writes one, and never after an
--- entry it has not hashed.
local function harm(leaf: string, damage: Damage, value: string, outside: string, newer: string)
  local entry = leaf .. "/" .. entry_name()
  local stamp = leaf .. "/.verified-" .. entry_name()
  local there = sys.lstat(entry)
  local is_file = there ~= nil and there.kind == "file"
  local function put_stamp(text: string)
    local long_ago = Clock.now_ns() // Clock.seconds(1) - 3540
    clear(stamp)
    assert(Fs.write(stamp, text))
    assert(Fs.set_mtime(stamp, long_ago))
  end
  if damage == "rewrite the entry" then
    -- In place: the inode the stamp names, with other bytes.
    if is_file then
      assert(Fs.chmod(entry, 0x1c0))
      local fd = assert(sys.open(entry, sys.O_WRONLY | sys.O_TRUNC))
      assert(Fs.from_fd(fd):write(value))
      assert(sys.close(fd))
      assert(Fs.chmod(entry, 0x140))
    end
  elseif damage == "replace the entry" then
    clear(entry)
    assert(Fs.write(entry, OTHER, 0x140))
  elseif damage == "remove the entry" then
    clear(entry)
  elseif damage == "change the entry's mode" then
    if is_file then assert(Fs.chmod(entry, assert(math.tointeger(tonumber(value, 8))))) end
  elseif damage == "link the entry elsewhere" then
    clear(entry)
    assert(Fs.symlink(outside, entry))
  elseif damage == "make the entry a directory" then
    clear(entry)
    assert(Fs.mkdirs(entry))
  elseif damage == "fill the entry's directory" then
    clear(entry)
    assert(Fs.mkdirs(entry .. "/held"))
  elseif damage == "remove the stamp" then
    clear(stamp)
  elseif damage == "garble the stamp" then
    put_stamp(value)
  elseif damage == "link the stamp elsewhere" then
    clear(stamp)
    assert(Fs.symlink(newer, stamp))
  elseif damage == "make the stamp a directory" then
    clear(stamp)
    assert(Fs.mkdirs(stamp))
  elseif damage == "leave a repair lock" then
    assert(Fs.write(leaf .. "/.repair-" .. entry_name(), "1\n"))
  end
end

--- What `leaf` holds: each name, and what lstat(2) says a write would change.
local function state_of(leaf: string): string
  local names: mut {string} = { table.unpack(assert(Fs.list(leaf))) }
  table.sort(names)
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    local st = assert(sys.lstat(leaf .. "/" .. name))
    out[#out + 1] = ("%s %s %d %d %d %d"):format(name, st.kind, st.mode, st.size, st.ino, st.mtime)
  end
  return table.concat(out, "\n")
end

local function fuzz_a_damaged_cache_gives_the_core_or_a_refusal(tmp: string): Fuzz.Target
  local program = tmp .. "/program"
  assert(Fs.write(program, header(true_fields(true)) .. PAYLOAD))
  local outside = tmp .. "/outside"
  assert(Fs.write(outside, OTHER, 0x140))
  -- Older than any stamp, so its date does not give it away.
  assert(Fs.set_mtime(outside, Clock.now_ns() // Clock.seconds(1) - 7200))
  -- Newer than any entry, so only being a link gives it away as a stamp.
  local newer = tmp .. "/newer"
  assert(Fs.write(newer, ""))
  assert(Fs.set_mtime(newer, Clock.now_ns() // Clock.seconds(1) + 7200))
  return Fuzz.target({
    name = "launcher cache",
    cost = 5,
    gen = gen_cache,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local home = tmp .. "/home"
      local under_home = fields[1] == "home"
      local leaf = if under_home then home .. "/.cache/cosmic/cores" else tmp .. "/named" end
      -- A leaf an earlier input took the owner's write from can be emptied again.
      if assert(Fs.status(leaf)).exists then assert(Fs.chmod(leaf, 0x1c0)) end
      clear(leaf)
      fill(leaf)
      local locked = false
      for i = 3, #fields, 2 do
        local damage = support.nth(fields, i)
        locked = locked or damage == "leave a repair lock"
        for _, known in ipairs(DAMAGES) do
          if known == damage then harm(leaf, known, support.nth(fields, i + 1), outside, newer) end
        end
      end
      local entry = leaf .. "/" .. entry_name()
      local stuck = assert(Fs.status(entry .. "/held")).exists
      local mode = support.nth(fields, 2)
      local private = mode ~= "0770" and mode ~= "1777"
      local before = state_of(leaf)
      local first = sys.lstat(entry)
      -- Nothing is wrong with the entry itself, whatever else is in the leaf.
      local sound = first ~= nil and first.kind == "file" and (first.mode & 0xfff) == 0x140 and Fs.read(entry) == CORE
      assert(Fs.chmod(leaf, assert(math.tointeger(tonumber(mode, 8)))))
      local env: mut {string:string} = { PATH = "/usr/bin:/bin" }
      env[if under_home then "HOME" else "COSMIC_PORTABLE_CACHE" end] = if under_home then home else leaf end
      local ended, said = launch(program, env)
      local left = assert(sys.lstat(leaf)).mode & 0xfff
      assert(Fs.chmod(leaf, 0x1c0))
      if ended == nil then return false, said end
      Fuzz.label(ended)
      if said:find("repairing", 1, true) ~= nil then Fuzz.label("repaired") end
      if assert(Fs.read(outside)) ~= OTHER then return false, "wrote through a symbolic link" end
      local lock = ".repair-" .. entry_name()
      local stray = left_behind(leaf, if locked then lock else "" end)
      if stray ~= nil then return false, "left " .. stray .. " in the cache: " .. said end
      if locked and not assert(Fs.status(leaf .. "/" .. lock)).exists then
        return false, "took another's lock"
      end
      -- A leaf under HOME may be given the sticky bit, and no leaf another bit.
      local given = assert(math.tointeger(tonumber(mode, 8)))
      if left ~= given and not (under_home and left == (given | 0x200)) then
        return false, ("left mode %04o on a leaf of mode %s: %s"):format(left, mode, said)
      end
      if mode == "0500" and state_of(leaf) ~= before then
        return false, "changed a read-only cache: " .. said
      end
      if ended ~= "refused" then
        -- Its stamp spares it the hash, so startup, told of one, would skip its own.
        if ended == "ran hashed" and #fields == 2 then
          return false, "claimed a hash it did not make"
        end
        local there = assert(sys.lstat(entry))
        if there.kind ~= "file" or Fs.read(entry) ~= CORE then
          return false, "ran, with other bytes cached"
        end
        -- A warm start, under HOME in a sticky leaf, reads neither mode: they are startup's to check.
        local warm = under_home and mode:sub(1, 1) == "1"
        if not warm and (there.mode & 0xfff) ~= 0x140 then
          return false, "ran an entry that is not 0500"
        end
        if not warm and not private then return false, "ran from a leaf others can write" end
      elseif private and sound then
        return false, "refused a sound entry: " .. said
      elseif private and mode ~= "0500" and not locked and not stuck then
        return false, "refused a cache it can repair: " .. said
      end
      return true, ""
    end,
    requires = { "ran", "ran hashed", "refused", "repaired" },
  })
end
