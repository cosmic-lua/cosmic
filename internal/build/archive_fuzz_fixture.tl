--- Shared fixtures for archive extraction fuzz tests (cosmic/archive_fuzz_test.tl via [`cosmic.archive`] and
--- cmd/cosmic/archive_fuzz_test.tl via `cosmic archive extract`). Provides an extraction generator using
--- [`Fuzz.pack`] fields and builds the archive it describes. Test support.

local Array = require("cosmic.array")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Stream = require("cosmic.stream")
local Tar = require("cosmic.tar")
local Zip = require("cosmic.zip")
local sys = require("cosmic.sys")

local record archive_fuzz_fixture
end

--- `@OUT@` stands for the directory beside the destination that nothing
--- may reach, spelled absolutely: the generator runs before the check
--- knows where that is.
local PARTS <const> = { "a", "b", "link", "..", ".", "", "@OUT@" }
local TARGETS <const> = { "a", "b", "..", "../..", "link", "link/..", "a/../..", "/", "@OUT@", "@OUT@/x", "../outside" }

--- Returns a path of one to three parts drawn from `from`, joined by `/`.
local function gen_path(src: Fuzz.Source, from: {string}): string
  local parts: mut {string} = {}
  repeat parts[#parts + 1] = Fuzz.pick(src, from) until not Fuzz.more(src, #parts, 3)
  return table.concat(parts, "/")
end

--- Path parts and link targets that extract accepts on their own. A path of these parts is relative with no `..`, and
--- a link to one of these targets stays inside wherever it sits. An archive of these entries is refused, if at all,
--- only for how they combine: a file where a directory must go, a path through a link, or a `link/..` whose `link` is
--- not a real directory. More targets through another name would leave few archives making a link.
local SAFE_PARTS <const> = { "a", "b", "link", "." }
local SAFE_TARGETS <const> = { "a", "b", "link", ".", "link/.." }

--- Generates an extraction encoded as [`Fuzz.pack`] fields: a format, the `links` option, a strip (`1` for
--- `strip_components`, `a` for `strip_prefix`), and then a kind, path, and body per entry. Entries are well formed
--- except for at most one hostile entry drawn from any part or target. Because extract refuses a whole archive at its
--- first unsafe path, archives with several hostile entries would rarely perform the writes that containment tests. A
--- pair of hostile entries that escapes only together (`a/x -> link/..` with `a/link -> ..`) is therefore never
--- drawn.
---
--- One input in nine is the escape that `target_crosses_link` refuses: a top-level `link -> .`, then `x -> link/..`,
--- which leads to dest's parent. Drawn from the other cases, it occurs about once in 6000 inputs.
function archive_fuzz_fixture.gen_extraction(src: Fuzz.Source): string
  local format = Fuzz.pick(src, { "tar", "tar.gz", "zip" })
  -- The high end, so shrinking toward the low end draws the rest.
  if src:int(0, 5) == 5 and format ~= "zip" then
    return Fuzz.pack({ format, "create", "", "symlink", "link", ".", "symlink", "x", "link/.." })
  end
  -- Links, what containment is most about, are drawn twice as often.
  local fields: mut {string} = { format, Fuzz.pick(src, { "skip", "create", "create" }), Fuzz.pick(src, { "", "1", "a" }) }
  local hostile_left = true
  repeat
    -- One entry in eight is hostile, until a hostile entry is chosen. The high end of the roll is hostile, so
    -- shrinking toward the low end makes an entry well-formed. Every entry draws this roll, so cutting an entry
    -- during shrinking leaves later draws aligned.
    local roll = src:int(0, 7)
    local hostile = hostile_left and roll == 7
    if hostile then hostile_left = false end
    local kind = Fuzz.pick(src, { "file", "dir", "symlink", "symlink" })
    if format == "zip" and kind == "symlink" then kind = "file" end
    fields[#fields + 1] = kind
    fields[#fields + 1] = gen_path(src, if hostile then PARTS else SAFE_PARTS end)
    fields[#fields + 1] = if kind == "symlink" then Fuzz.pick(src, if hostile then TARGETS else SAFE_TARGETS end) elseif kind == "file" then Fuzz.bytes(src, 8) else "" end
  until not Fuzz.more(src, (#fields - 3) // 3, 6)
  return Fuzz.pack(fields)
end

--- Returns the archive that `fields` describe, with `@OUT@` replaced by `outside`.
function archive_fuzz_fixture.build(fields: {string}, outside: string): string?
  local out = Stream.collect()
  local format = fields[1]
  local function place(s: string): string
    return (s:gsub("@OUT@", outside))
  end
  if format == "zip" then
    local zw = Zip.writer(out, { deterministic = true })
    for i = 4, #fields, 3 do
      -- [`archive_fuzz_fixture.gen_extraction`] makes three fields per entry after the first three.
      local path = place(Array.at(fields, i + 1))
      if fields[i] == "dir" then
        local _, _ = zw:add_dir(path)
      else
        local _, _ = zw:add_file(path, Array.at(fields, i + 2))
      end
    end
    local wrote, _ = zw:close()
    if not wrote then return nil end
    return out:result()
  end
  local tw = Tar.writer(out, { deterministic = true })
  for i = 4, #fields, 3 do
    local kind, path = fields[i], place(Array.at(fields, i + 1))
    if kind == "file" then
      local _, _ = tw:add_file(path, Array.at(fields, i + 2))
    elseif kind == "dir" then
      local _, _ = tw:add_dir(path)
    else
      local _, _ = tw:add_symlink(path, place(Array.at(fields, i + 2)))
    end
  end
  local wrote, _ = tw:close()
  if not wrote then return nil end
  local archive = out:result()
  if format == "tar.gz" then
    local enc, _ = Compress.encoder("gzip")
    if enc == nil then return nil end
    local head, _ = enc:update(archive)
    local tail, _ = enc:finish()
    if head == nil or tail == nil then return nil end
    archive = head .. tail
  end
  return archive
end

--- Returns the contents of `dir` as sorted lines: every path with its kind and its body or link target.
function archive_fuzz_fixture.snapshot(dir: string): string
  local lines: mut {string} = {}
  local function walk(at: string, prefix: string)
    local entries, _ = sys.readdir(at)
    if entries == nil then return end
    for name, kind in pairs(entries) do
      local path = at .. "/" .. name
      local line = prefix .. name .. " " .. kind
      if kind == "link" then
        local target, _ = Fs.readlink(path)
        line = line .. " " .. tostring(target)
      elseif kind == "file" then
        local body, _ = Fs.read(path)
        line = line .. " " .. tostring(body)
      end
      lines[#lines + 1] = line
      if kind == "dir" then walk(path, prefix .. name .. "/") end
    end
  end
  walk(dir, "")
  table.sort(lines)
  return table.concat(lines, "\n")
end

return archive_fuzz_fixture
