--- Proves with CBMC what the Wuffs compiler does not: that functions of the core's C keep to their memory with the numbers
--- that a parser in Wuffs returns. Run it by hand after a change to one of the C files below, or to its parser.
---
---     bin/cosmic test/proofs/run.tl [name...]
---
--- Run it at the root of the checkout. With names it makes those proofs alone. It needs `cbmc` 5.95 on PATH
--- (`apt-get install cbmc` on Ubuntu 24.04), and about 3 GB of memory. CBMC 6.4 makes most of the proofs too, but `fields` takes
--- it more than 15 GB. A proof is of the functions and the bounds that its row says, over
--- any bytes and any integer arguments. What the model of the Lua API leaves out is in `lua_model.h`.
---
--- A proof can pass because it reaches nothing. So each is made again with a fault planted in a copy of the C, and must
--- fail then. It exits 0 only where every proof asked for holds and finds its fault.
---
--- The proofs of tags and of protobuf's C put a stand-in in place of the parser, which returns all that the parser may: so
--- they hold for long inputs too. `protobuf_reader` proves what protobuf's stand-in takes for true.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")

local HERE <const> = "test/proofs"

--- A text of a core file, found there once, and what the planted fault has in its place.
local record Edit
  from: string
  to: string
end

local record Proof
  name: string
  --- What is proven, for whom reads the output.
  says: string
  --- The C that is proven, in core/ or here. A file here is named `.h` as only CBMC, whose built-ins it calls, compiles it.
  source: string
  --- The function the proof starts in, its arguments any values.
  starts: string
  --- The most bytes of an input, as C.
  most: string
  options: {string}
  --- Checks beside the assertions: none where the Wuffs compiler has made them.
  checks: {string}
  --- The file of core/ that the fault goes in.
  faulty: string
  fault: {Edit}
end

local MEMORY <const>: {string} = {
  "--bounds-check", "--pointer-check", "--pointer-overflow-check", "--signed-overflow-check", "--undefined-shift-check",
  "--div-by-zero-check",
}

local proofs: {Proof} = {
  {
    name = "chunks", says = "chunks_join, texts of up to 12 bytes, so two chunks", source = "chunks.c", starts = "chunks_join",
    most = "12", options = { "--unwind", "14" },
    checks = MEMORY, faulty = "chunks.c", fault = { { from = "luaL_buffinitsize(L, &out, joined)", to = "luaL_buffinitsize(L, &out, joined - 1)" } },
  },
  {
    name = "fields", says = "fields_read, texts of up to 8 bytes, so two lines", source = "fields.c", starts = "fields_read",
    most = "8", options = { "--unwind", "12" },
    checks = MEMORY, faulty = "fields.c", fault = { { from = "- value, value);", to = "- value, value + 3);" } },
  },
  {
    name = "delta", says = "delta_apply, a base and a delta of up to 8 bytes", source = "delta.c", starts = "delta_apply",
    most = "8", options = { "--unwind", "12" },
    checks = MEMORY, faulty = "delta.c", fault = { { from = "luaL_buffinitsize(L, &out, size)", to = "luaL_buffinitsize(L, &out, size - 1)" } },
  },
  {
    name = "hpack_encode", says = "hpack_encode, texts of up to 4 bytes", source = "hpack.c", starts = "hpack_encode",
    most = "4", options = { "--unwind", "9" },
    checks = MEMORY, faulty = "hpack.c", fault = { { from = "luaL_buffinitsize(L, &out, size)", to = "luaL_buffinitsize(L, &out, size - 1)" } },
  },
  {
    name = "hpack_decode", says = "hpack_decode, codes of up to 6 bytes", source = "hpack.c", starts = "hpack_decode",
    most = "6", options = { "--unwind", "11", "--unwindset", "wuffs_hpack__coder__decode.1:27" },
    checks = MEMORY, faulty = "hpack.c", fault = { { from = "luaL_buffinitsize(L, &out, room)", to = "luaL_buffinitsize(L, &out, 8)" } },
  },
  {
    name = "protobuf_reader", says = "the lengths of a protobuf field, messages of up to 2^50 bytes",
    source = "protobuf_reader.h", starts = "one_field", most = "((size_t)1 << 50)", options = { "--unwind", "11" },
    checks = {}, faulty = "protobuf_wuffs.h", fault = {
      { from = "if (v_length > ((uint64_t)(v_rest.len))) {", to = "if (0) {" },
      { from = "f_f_length = ((uint64_t)(v_rest.len));", to = "f_f_length = v_length;" },
    },
  },
  {
    name = "protobuf_fields", says = "protobuf_decode, message_bytes and message_string, 2 fields, messages of up to 2^40 bytes",
    source = "protobuf_fields.h", starts = "decode_and_ask", most = "((size_t)1 << 40)",
    options = { "--unwind", "6", "-DFIELDS=2", "-DMADE=2" },
    checks = MEMORY, faulty = "protobuf.c", fault = { { from = "e->value += offset;", to = "e->value += offset + 1;" } },
  },
  {
    name = "protobuf_inside", says = "message_message, a message of 1 field inside one of 1, of up to 2^20 bytes",
    source = "protobuf_fields.h", starts = "decode_inside", most = "((size_t)1 << 20)",
    options = { "--unwind", "6", "-DFIELDS=1", "-DMADE=1" },
    checks = MEMORY, faulty = "protobuf.c", fault = { { from = "e->value += offset;", to = "e->value += offset * 2;" } },
  },
  {
    name = "protobuf_slots", says = "push_message and slot_of, up to 4 fields", source = "protobuf_fields.h",
    starts = "slots_fit", most = "8", options = { "--unwind", "10", "-DFIELDS=1", "-DMADE=4" },
    checks = MEMORY, faulty = "protobuf.c", fault = { { from = "shift -= 1;", to = "shift -= 2;" } },
  },
  {
    name = "tags", says = "tags_next, 2 attributes, parts decoded in 2 rounds, texts of up to 2^20 bytes", source = "tags_parts.h",
    starts = "tags_next", most = "((size_t)1 << 20)", options = { "--unwind", "9", "--unwindset", "tags_next.0:4,push_part.0:3", "-DATTRIBUTES=2" },
    checks = MEMORY, faulty = "tags.c", fault = { { from = "(lua_Unsigned)at > size ?", to = "(lua_Unsigned)at > size + 2 ?" } },
  },
}

--- What CBMC is told of every proof: to check that the bound of each loop is enough, and where the headers are.
local COMMON <const>: {string} = {
  "--unwinding-assertions", "--drop-unused-functions", "--slice-formula", "-I", HERE, "-I", "core",
  "-I", "vendor/lua/src", "-I", "vendor/wuffs/release/c", "-I", "vendor/aws-lc/include",
}

--- What CBMC says where a loop goes on past its bound: a fault of the proof, not of the C.
local BOUND <const> = "unwinding assertion"

--- Runs `proof` in `dir`, whose own files stand before those of core/: whether it holds, and the lines that say why not.
--- nil where CBMC comes to no answer, with what it said last.
local function made(cbmc: string, proof: Proof, dir: string): (boolean?, {string})
  local main = dir .. "/main.c"
  Fs.write(main, '#include "lua_model.h"\n#include "' .. proof.source .. '"\n')!
  local argv: mut {string} = { cbmc, main, "--function", proof.starts, "-DMOST=" .. proof.most, "-I", dir }
  table.move(COMMON, 1, #COMMON, #argv + 1, argv)
  table.move(proof.checks, 1, #proof.checks, #argv + 1, argv)
  table.move(proof.options, 1, #proof.options, #argv + 1, argv)
  local ran = Child.run(argv, { stdin = "null", stdout = "capture", stderr = "stdout", timeout_ns = Clock.minutes(15) })!
  local out = assert(ran.stdout)
  if ran.ok then return true, {} end
  -- CBMC exits 10 where a check fails, and otherwise where it could not try.
  if ran.timed_out then return nil, { "it ran out of time" } end
  if ran.code ~= 10 then return nil, { out:sub(-2000) } end
  local faults: mut {string} = {}
  for line in out:gmatch("[^\n]+") do
    if line:sub(-9) == ": FAILURE" then table.insert(faults, line) end
  end
  return false, faults
end

--- The file of core/ that the fault of `proof` goes in, with the fault.
local function planted(proof: Proof): string
  local text = Fs.read("core/" .. proof.faulty)!
  for _, edit in ipairs(proof.fault) do
    local first, last = text:find(edit.from, 1, true)
    assert(first ~= nil and last ~= nil and text:find(edit.from, last + 1, true) == nil,
      proof.name .. ": core/" .. proof.faulty .. " does not hold this once, so the fault to plant needs an update: " .. edit.from)
    text = text:sub(1, first - 1) .. edit.to .. text:sub(last + 1)
  end
  return text
end

--- Whether `proof` holds, and fails with its fault.
local function judged(cbmc: string, proof: Proof): boolean
  local dir = Fs.mkdtemp("cosmic-proof-")!
  local _removed <close> = Defer.new(function() local _, _ = Fs.remove_tree(dir) end)
  local sound, faulty = dir .. "/sound", dir .. "/faulty"
  Fs.mkdirs(sound)!
  Fs.mkdirs(faulty)!
  Fs.write(faulty .. "/" .. proof.faulty, planted(proof))!
  local begun = Clock.monotonic_ns()
  local holds, faults = made(cbmc, proof, sound)
  if holds ~= true then
    print(proof.name .. (if holds == nil then ": NO ANSWER" else ": FAILS" end) .. "\n  " .. table.concat(faults, "\n  "))
    return false
  end
  local missed, found = made(cbmc, proof, faulty)
  if missed == nil then
    print(proof.name .. ": NO ANSWER with its planted fault\n  " .. table.concat(found, "\n  "))
    return false
  end
  local real = false
  for _, line in ipairs(found) do
    if line:find(BOUND, 1, true) == nil then real = true end
  end
  if not real then
    print(proof.name .. ": PROVES NOTHING: it does not find the fault planted in " .. proof.faulty)
    return false
  end
  print(("%s: holds, and finds its planted fault, in %d s (%s)"):format(proof.name,
    (Clock.monotonic_ns() - begun) // 1000000000, proof.says))
  return true
end

return function(names: {string}): integer
  local wanted: mut {string: boolean} = {}
  for _, name in ipairs(names) do
    wanted[name] = true
  end
  local cbmc = assert(Proc.find("cbmc"), "cbmc is not on PATH")
  -- A fault that fits its file no more is found at once, not after the proofs ahead of it.
  for _, proof in ipairs(proofs) do
    planted(proof)
  end
  local wrong = 0
  for _, proof in ipairs(proofs) do
    if #names == 0 or wanted[proof.name] == true then
      wanted[proof.name] = nil
      if not judged(cbmc, proof) then wrong = wrong + 1 end
    end
  end
  for name in pairs(wanted) do
    wrong = wrong + 1
    print("no proof is named " .. name)
  end
  return if wrong == 0 then 0 else 1 end
end
