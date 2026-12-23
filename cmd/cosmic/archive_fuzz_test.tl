--- A fuzz property for `cosmic archive extract` (cmd/cosmic/archive.tl): an archive read from standard input is
--- unpacked into a stage and moved into place -- into the destination it is staged in, through `resolve_in` for a link
--- that passes through a directory the destination already holds, and onto the files it holds; or renamed whole to a
--- destination that did not exist -- and that answers as extracting the same bytes from a file does, straight into the
--- same destination: the same exit status and, where both wrote, the same tree. A staged extraction that is
--- refused leaves the destination as it was. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local bare_fixture = require("internal.build.bare_fixture")
local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Stream = require("cosmic.stream")
local archive = require("cmd.cosmic.archive")
local fixture = require("internal.build.archive_fuzz_fixture")
local sys = require("cosmic.sys")

--- What a run of the verb said.

--- `cosmic archive` with `words` after it, with `stdin` standing in for standard input.
local function run(words: {string}, stdin?: string): bare_fixture.Ran
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return archive.run(bare_fixture.argv("archive", words), {
      out = io.out,
      err = io.err,
      stdin = function(): Stream.Reader?, string
        if stdin == nil then return nil, "no standard input in this test" end
        return Stream.from_string(stdin), ""
      end,
    })
  end)
end

--- Paths and link targets of what the destination holds before the extraction: names the archive's safe entries
--- use too ([`fixture.gen_extraction`]), so its entries land on them, beside them and under them. A held link may lead
--- out of the destination (`..`), which neither way may write through.
local HELD_PATHS <const> = { "a", "b", "link", "a/b", "b/a", "a/link", "c" }
local HELD_TARGETS <const> = { "a", "b", ".", "c", "a/b", "..", "/dev/null" }

--- An extraction into a destination, as [`Fuzz.pack`] fields: `--force` or not ("1", "0"); where it goes ("held",
--- "new" for a destination that does not exist yet); `--max-bytes` ("" for none); a member to select ("" for all);
--- what the destination holds (packed fields of a kind, a path and a body or target each); then the archive (packed, as
--- [`fixture.gen_extraction`] draws it). Two inputs in nine are a link through a directory the destination holds and the
--- archive does not, which only `resolve_in` lets pass, and two in nine a held file, link or FIFO where the archive has a file.
local function gen_staged(src: Fuzz.Source): string
  -- The low ends: no force, which refuses an overwrite before anything is written; no limit; no member.
  local force: string = tostring(src:int(0, 1))
  local where = if src:int(0, 4) == 4 then "new" else "held" end
  local cap = if src:int(0, 3) == 3 then tostring(src:int(0, 40)) else "" end
  local member = if src:int(0, 3) == 3 then Fuzz.pick(src, { "a", "b", "link", "x", "y" }) else "" end
  local held: mut {string} = {}
  local extraction: string
  local shape = src:int(0, 8)
  if shape == 6 or shape == 8 then
    -- A held file or link, and the archive's file of the same name over it, forced.
    local path = Fuzz.pick(src, { "a", "link/a", "b" })
    local kind = Fuzz.pick(src, { "file", "symlink", "fifo", "device" })
    local body = if kind == "file" then "old" elseif kind == "device" then "/dev/null" else "c" end
    held = { "dir", "link", "", if kind == "device" then "symlink" else kind end, path, body }
    force = "1"
    local entries: mut {string} = { "tar", "create", "", "file", path, Fuzz.bytes(src, 4) }
    if src:int(0, 1) == 1 then
      -- A link of that name after the file: only the refusal of the file as it is staged names a held FIFO, since the
      -- stage then holds the link alone, which the move puts there.
      for _, field in ipairs({ "symlink", path, "c" }) do
        entries[#entries + 1] = field
      end
    end
    extraction = Fuzz.pack(entries)
  elseif shape == 5 or shape == 7 then
    -- The high end: held `<dir>` real, and an archive link `y -> <dir>/..` with a file under it.
    local dir = Fuzz.pick(src, { "link", "a" })
    held = { "dir", dir, "" }
    extraction = Fuzz.pack({ "tar", "create", "", "symlink", "y", dir .. "/..", "file", "z", Fuzz.bytes(src, 4) })
  else
    extraction = fixture.gen_extraction(src)
    -- Held paths are the archive's own as often as not, so its entries land on what is held.
    local paths: mut {string} = {}
    local drawn = Fuzz.unpack(extraction)
    for i = 5, #drawn, 3 do
      paths[#paths + 1] = Array.at(drawn, i)
    end
    while Fuzz.more(src, #held // 3, 4) do
      local kind = Fuzz.pick(src, { "file", "dir", "symlink", "fifo" })
      local path = if #paths > 0 and src:int(0, 1) == 1 then Fuzz.pick(src, paths) else Fuzz.pick(src, HELD_PATHS) end
      local body = if kind == "symlink" then Fuzz.pick(src, HELD_TARGETS) elseif kind == "file" then
        Fuzz.bytes(src, 4) else "" end
      held[#held + 1] = kind
      held[#held + 1] = path
      held[#held + 1] = body
    end
  end
  return Fuzz.pack({ force, where, cap, member, Fuzz.pack(held), extraction })
end

--- `dest` made to hold what `held` says, each entry in order, where its parent can be made: the same bytes always
--- make the same tree.
local function lay_out(dest: string, held: {string})
  assert(Fs.mkdirs(dest))
  for i = 1, #held - 2, 3 do
    local kind, path, body = held[i], dest .. "/" .. Array.at(held, i + 1), Array.at(held, i + 2)
    local parent_made, _ = Fs.mkdirs(Fs.dirname(path))
    local taken, _ = Fs.status(path)
    if parent_made == true and taken ~= nil and not taken.exists then
      if kind == "file" then
        local _, _ = Fs.write(path, body)
      elseif kind == "dir" then
        local _, _ = Fs.mkdirs(path)
      elseif kind == "fifo" then
        local _, _ = sys.mkfifo(path, 384)
      else
        local _, _ = Fs.symlink(body, path)
      end
    end
  end
end

--- The lines of a [`fixture.snapshot`], by the path each starts with.
local function by_path(snapshot: string): {string: string}
  local lines: mut {string: string} = {}
  for line in snapshot:gmatch("[^\n]+") do
    lines[line:match("^(%S+)") or line] = line
  end
  return lines
end

--- Whether an entry of `extraction` (its fields as [`fixture.gen_extraction`] draws them) is a link whose target
--- passes through a directory `held` makes that the archive does not: what only `resolve_in` lets pass.
local function through_held(held: {string}, extraction: {string}): boolean
  local made: mut {string: boolean} = {}
  for i = 4, #extraction - 2, 3 do
    made[Array.at(extraction, i + 1)] = true
  end
  for i = 4, #extraction - 2, 3 do
    if extraction[i] == "symlink" then
      local first = Array.at(extraction, i + 2):match("^([^/]+)/") or ""
      for j = 1, #held - 2, 3 do
        if held[j] == "dir" and held[j + 1] == first and made[first] == nil then return true end
      end
    end
  end
  return false
end

-- TODO: check what a move into place keeps that a snapshot does not show (the mtimes of the directories it keeps),
-- and that a move that fails partway is undone whole, once a test can make one of apply_steps' renames fail.
local function fuzz_a_staged_extraction_answers_as_a_direct_one_into_the_same_destination(tmp: string): Fuzz.Target
  local tmp_absolute, _ = Fs.absolute(tmp)
  local case = (tmp_absolute or tmp) .. "/case"
  return Fuzz.target({
    name = "archive verb staged extraction parity",
    gen = gen_staged,
    requires = { "both wrote", "both refused", "replaced a held file", "through a held directory", "into a new destination",
      "a selected member", "under a limit", "refused a held special file" },
    shares = { ["both wrote"] = 0.1 },
    check = function(input: string): boolean, string
      local _, _ = Fs.remove_tree(case)
      local outside = case .. "/outside"
      assert(Fs.mkdirs(outside))
      local fields = Fuzz.unpack(input)
      local held = Fuzz.unpack(fields[5] or "")
      local drawn = Fuzz.unpack(fields[6] or "")
      local extraction: mut {string} = {}
      for i, field in ipairs(drawn) do
        extraction[i] = field
      end
      -- A zip on standard input is spooled to a file and extracted directly, with no stage: its entries go in a tar.
      if extraction[1] == "zip" then extraction[1] = "tar" end
      local bytes = fixture.build(extraction, outside)
      if bytes == nil then return true, "" end
      local file = case .. "/archive"
      assert(Fs.write(file, bytes))
      local direct, staged = case .. "/direct", case .. "/staged"
      local new = fields[2] == "new"
      if new then
        direct, staged = direct .. "/new/dest", staged .. "/new/dest"
      else
        lay_out(direct, held)
        lay_out(staged, held)
      end
      local before = fixture.snapshot(staged)
      local words: mut {string} = { "extract" }
      if fields[1] == "1" then words[#words + 1] = "--force" end
      if fields[3] ~= nil and fields[3] ~= "" then
        words[#words + 1] = "--max-bytes"
        words[#words + 1] = fields[3]
      end
      local by_file: mut {string} = { table.unpack(words) }
      local by_stdin: mut {string} = { table.unpack(words) }
      for _, word in ipairs({ file, "-C", direct }) do
        by_file[#by_file + 1] = word
      end
      for _, word in ipairs({ "-", "-C", staged }) do
        by_stdin[#by_stdin + 1] = word
      end
      local member = fields[4] or ""
      if member ~= "" then
        by_file[#by_file + 1] = member
        by_stdin[#by_stdin + 1] = member
      end
      local from_file, from_stdin = run(by_file), run(by_stdin, bytes)
      if new then Fuzz.label("into a new destination") end
      if member ~= "" then Fuzz.label("a selected member") end
      if fields[3] ~= nil and fields[3] ~= "" then Fuzz.label("under a limit") end
      -- A refusal says the same of both, but for the archive's name and the destination's path.
      local function words_of(err: string, dest: string, archive_name: string): string
        local plain = err:gsub(dest:gsub("%p", "%%%0"), "DEST")
        return (plain:gsub(archive_name:gsub("%p", "%%%0"), "ARCHIVE"))
      end
      local file_words = words_of(from_file.err, direct, file)
      local stdin_words = words_of(from_stdin.err, staged, "standard input")
      if from_file.code ~= from_stdin.code or file_words ~= stdin_words then
        return false, ("file: exit %d: %s\nstandard input: exit %d: %s"):format(from_file.code, from_file.err,
          from_stdin.code, from_stdin.err)
      end
      local after = fixture.snapshot(staged)
      if from_file.code ~= 0 then
        if after ~= before then
          return false, "a refused staged extraction changed the destination: " .. from_stdin.err ..
            "\nbefore:\n" .. before .. "\nafter:\n" .. after
        end
        Fuzz.label("both refused")
        -- What only [`Fs.create_refusal`] says, of a FIFO or of a link to a device.
        if from_file.err:find("which writing a file here would replace", 1, true) ~= nil then
          Fuzz.label("refused a held special file")
        end
        return true, ""
      end
      local wrote = fixture.snapshot(direct)
      if wrote ~= after then
        return false, "file:\n" .. wrote .. "\nstandard input:\n" .. after
      end
      Fuzz.label("both wrote")
      if not new and through_held(held, extraction) then Fuzz.label("through a held directory") end
      local was = by_path(before)
      for path, line in pairs(by_path(after)) do
        local held_line = was[path]
        if held_line ~= nil and held_line ~= line and held_line:match("^%S+ dir") == nil then
          Fuzz.label("replaced a held file")
        end
      end
      return true, ""
    end,
  })
end
