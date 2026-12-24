--- What the core makes of git's deltas (core/delta.c, core/delta.wuffs), and what it refuses. That a pack's deltas read back
--- as git applies them is cosmic/git_fuzz_test.tl's to check.
local Bench = require("cosmic.bench")
local Test = require("cosmic.test")
local raw = require("internal.cosmic.delta")

local MOST <const> = 1 << 28

--- `n` as a delta writes a size: low bits first.
local function size_bytes(n: integer): string
  local out: mut {string} = {}
  repeat
    local low = n & 0x7F
    n = n >> 7
    out[#out + 1] = string.char(if n > 0 then low | 0x80 else low end)
  until n == 0
  return table.concat(out)
end

--- A delta on `base` whose result it says has `made` bytes, of the opcodes `ops`.
local function delta(base: string, made: integer, ops: string): string
  return size_bytes(#base) .. size_bytes(made) .. ops
end

local function test_copies_and_inserts_make_the_result()
  local base = "0123456789"
  assert(raw.apply(base, delta(base, 0, ""), MOST) == "")
  assert(raw.apply("", delta("", 3, "\3new"), MOST) == "new")
  -- Offset 2 and size 3; an insert; offset 0, which no byte says, and size 1; the whole.
  local ops = "\x91\2\3" .. "\2ab" .. "\x90\1" .. "\x90\10"
  assert(raw.apply(base, delta(base, 16, ops), MOST) == "234ab00123456789")
  assert(raw.apply(base, delta(base, 127, "\127" .. ("i"):rep(127)), MOST) == ("i"):rep(127))
end

--- Each byte of an offset and of a size, and the size that no byte says, which is 64 KiB.
local function test_a_copy_reads_every_byte_of_its_offset_and_size()
  local base = ("0123456789abcdef"):rep((1 << 24) // 16) .. "the end"
  local function copy(op: string, offset: integer, size: integer)
    local got = raw.apply(base, delta(base, size, op), MOST)
    assert(got == base:sub(offset + 1, offset + size), "offset " .. tostring(offset) .. " size " .. tostring(size))
  end
  copy("\x80", 0, 0x10000)
  copy("\x81\5", 5, 0x10000)
  copy("\x9f\1\2\3\0\4", 0x030201, 4)
  copy("\x98\1\7", 1 << 24, 7)
  copy("\xf0\1\2\3", 0, 0x030201)
  copy("\xe0\2\3", 0, 0x030200)
  assert(raw.apply(base, delta(base, 8, "\x98\1\8"), MOST) == nil, "one byte past the base")
end

local function test_each_refusal_says_why()
  local base = "0123456789"
  local cases: {{string}} = {
    { "", "base size mismatch" },
    { "\x8a", "base size mismatch" },
    { "\9\0", "base size mismatch" },
    { "\10", "result too large" },
    { "\10\x80", "result too large" },
    { "\10" .. size_bytes(MOST + 1), "result too large" },
    { "\10" .. ("\xff"):rep(9), "result too large" },
    { "\10\1\x91", "copy runs past its end" },
    { "\10\1\x91\0", "copy runs past its end" },
    { "\10\1\xff\0\0\0\0\1\0", "copy runs past its end" },
    { "\10\1\x91\10\1", "copies past its base" },
    { "\10\1\x91\11\1", "copies past its base" },
    { "\10\11\x90\11", "copies past its base" },
    { "\10\1\x9f\xff\xff\xff\xff\1", "copies past its base" },
    { "\10\1\x80", "copies past its base" },
    { "\10\2\2a", "insert runs past its end" },
    { "\10\1\1", "insert runs past its end" },
    { "\10\1\0", "holds a reserved opcode" },
    { "\10\1\1a\0", "holds a reserved opcode" },
    { "\10\1\2ab", "result larger than it says" },
    { "\10\9\x90\10", "result larger than it says" },
    { "\10\0\1a", "result larger than it says" },
    { "\10\1", "result size mismatch" },
    { "\10\11\x90\10", "result size mismatch" },
  }
  for i, case in ipairs(cases) do
    local got, why = raw.apply(base, case[1]!, MOST)
    assert(got == nil and why == "delta: " .. case[2]!, tostring(i) .. ": " .. tostring(why))
  end
end

local function test_the_result_has_at_most_the_bytes_the_caller_takes()
  assert(raw.apply("ab", delta("ab", 2, "\x90\2"), 2) == "ab")
  local got, why = raw.apply("ab", delta("ab", 2, "\x90\2"), 1)
  assert(got == nil and why == "delta: result too large", tostring(why))
  assert(raw.apply("", delta("", 0, ""), 0) == "")
  Test.raises(function()
    raw.apply("", delta("", 0, ""), -1)
  end, "a size expected")
end

--- A size is of 9 bytes at the most, and the tenth is a step's: this reader's limit, and not git's. An object is
--- known by its hash, so what is read another way than git reads it does not pass for the object git means.
local function test_a_size_ends_at_its_ninth_byte()
  local base = "ab"
  local long = "\x82" .. ("\x80"):rep(8)
  assert(raw.apply(base, long .. "\2\x90\2", MOST) == "ab")
  assert(raw.apply(base, long .. long .. "\x90\2", MOST) == "ab")
end

--- A delta of a source file of 60 KiB in 3,000 small steps: a copy of 30 bytes and an insert of 5, in turn.
local function bench_apply_small_steps(b: Bench.B)
  local base = ("a line of a source file, as long as they are\n"):rep(1365)
  local ops: mut {string} = {}
  local made = 0
  for at = 0, #base - 40, 40 do
    ops[#ops + 1] = string.char(0x93, at & 0xFF, at >> 8, 30) .. "\5edits"
    made = made + 35
  end
  local text = delta(base, made, table.concat(ops))
  b.reset()
  for _ = 1, b.n do
    assert(raw.apply(base, text, MOST) ~= nil)
  end
end
