--- `cosmic archive`: list, unpack and pack the archives a file turns out
--- to be, for the question ("what is in this release tarball?") that a
--- script costs more than. It is [`cosmic.archive`] (which detects a zip
--- or a plain, gzip, xz, bzip2 or zstd tar from the file's first bytes, not
--- its name, and refuses a member that would land outside the target,
--- and writes the format a file's name asks for) behind a command
--- line.
---
--- Like `cosmic json` it prints no summary: its standard output is data
--- (a listing, the paths written) for a pipe or a `$(...)`, and its exit
--- status says how it went: 0 done, 1 a member that is not in the
--- archive, or files that `extract` or `create` would overwrite without
--- `--force`, 2 a command line it refuses, 5 an archive, an input or an
--- output it cannot use, a name `--json` cannot write, or an archive it will not unpack. Complaints go
--- to standard error. Its spec's
--- `bare = true` makes it one of the bare verbs (internal/build/bare.tl).

local Archive = require("cosmic.archive")
local type Failure = require("cosmic.failure")
local Verb = require("cmd.cosmic.help.archive")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")
local plural = require("internal.build.plural")
local String = require("cosmic.string")

--- The `cosmic archive` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- Standard input ([`bare.stdin`]). Read as it comes, never whole: an archive of any size passes
    --- through.
    stdin: bare.Stdin
  end
end

--- What a run ends with: an exit code and the complaint that goes
--- with it (none for 0).
local record Outcome
  code: integer
  why: string
end

local function fail(code: integer, why: string): Outcome
  return { code = code, why = why }
end

--- An archive module's message, less the "archive: " it starts with,
--- since the complaint names the verb already.
local function bare_message(message: string): string
  return (message:gsub("^archive: ", ""))
end

--- How `file` is named in a message: standard input by that name,
--- not by its `-`.
local function named(file: string): string
  return if file == "-" then "standard input" else file end
end

--- What went wrong reading `path` -- which is `file`, or a temporary
--- copy of standard input -- as one message naming the input once.
local function trouble_of(file: string, path: string, why: string): string
  local message = bare_message(why)
  if path ~= file then
    local start, stop = message:find(path, 1, true)
    while start ~= nil and stop ~= nil do
      message = message:sub(1, start - 1) .. "standard input" .. message:sub(stop + 1)
      start, stop = message:find(path, 1, true)
    end
  end
  if message:find(named(file), 1, true) == nil then
    message = named(file) .. ": " .. message
  end
  return message
end

--- `path` without its `.` and empty components, so `./a//b/` and `a/b`
--- are one name.
local function normal(path: string): string
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    if part ~= "." then parts[#parts + 1] = part end
  end
  return table.concat(parts, "/")
end

local function has_dotdot(path: string): boolean
  for part in (path .. "/"):gmatch("([^/]*)/") do
    if part == ".." then return true end
  end
  return false
end

--- The first `n` bytes of `source` (fewer at its end), read and not yet
--- put back ([`Stream.prepend`] does that), or nil and why when a read
--- failed, which closes `source`.
local function peek(source: Stream.Reader, n: integer): string?, string
  local parts: mut {string} = {}
  local have = 0
  while have < n do
    local chunk, why = source:read(n - have)
    if chunk == nil then
      local _, _ = source:close()
      return nil, tostring(why)
    end
    if chunk == false then break end
    parts[#parts + 1] = chunk
    have = have + #chunk
  end
  return table.concat(parts), ""
end

--- Writes `source` to a file in a temporary directory, a chunk at a
--- time, and closes `source`: the directory and the path, or nil and
--- why. The caller removes the directory.
local function spool(source: Stream.Reader): string?, string
  local dir, dir_why = Fs.mkdtemp("cosmic-archive-")
  if dir == nil then
    local _, _ = source:close()
    return nil, tostring(dir_why)
  end
  local path = dir .. "/stdin"
  local sink, sink_why = Stream.create(path)
  if sink == nil then
    local _, _ = source:close()
    local _, _ = Fs.remove_tree(dir)
    return nil, tostring(sink_why)
  end
  local copied, why = Stream.copy(source, sink)
  local _, _ = source:close()
  local closed, close_why = false, ""
  if copied ~= nil then
    local ok, trouble = sink:close()
    closed = ok == true
    if not ok then close_why = tostring(trouble) end
  else
    local _, _ = sink:abort()
  end
  if copied == nil or not closed then
    local _, _ = Fs.remove_tree(dir)
    return nil, if why ~= nil then tostring(why) else close_why end
  end
  return dir, ""
end

--- Runs `on_path` on a file holding the archive to read: `file` itself,
--- or, for a zip on standard input, that written out to a temporary
--- file (removed after): a zip's central directory is at its end, so it
--- is read by seeking, not in one pass. Any other archive on standard
--- input is handed to `on_stream` as it arrives, with the bytes sniffed
--- for the format put back.
local function with_archive(file: string, to: verb.Io, on_path: function(string): Outcome,
                            on_stream: function(Stream.Reader): Outcome): Outcome
  if file ~= "-" then return on_path(file) end
  local source, why = to.stdin()
  if source == nil then return fail(bare.undone, why) end
  local head, peek_why = peek(source, 4)
  if head == nil then return fail(bare.undone, trouble_of(file, file, peek_why)) end
  local replay = Stream.prepend(head, source)
  if head ~= "PK\3\4" and head ~= "PK\5\6" then return on_stream(replay) end
  local dir, spool_why = spool(replay)
  if dir == nil then return fail(bare.undone, spool_why) end
  local outcome = on_path(dir .. "/stdin")
  local _, _ = Fs.remove_tree(dir)
  return outcome
end

--- The entries of `file`, for `body`. A tar on standard input is read as
--- it arrives, with no file and memory that stays bounded; a zip there
--- is spooled to a temporary file first, since it is read by seeking.
local function with_entries(file: string, to: verb.Io,
                            body: function({Archive.Entry}): Outcome): Outcome
  if file ~= "-" then
    local entries, why = Archive.list(file)
    if entries == nil then return fail(bare.undone, trouble_of(file, file, tostring(why))) end
    return body(entries)
  end
  local source, why = to.stdin()
  if source == nil then return fail(bare.undone, why) end
  local head, peek_why = peek(source, 4)
  if head == nil then return fail(bare.undone, trouble_of(file, file, peek_why)) end
  local replay = Stream.prepend(head, source)
  if head == "PK\3\4" or head == "PK\5\6" then
    local dir, spool_why = spool(replay)
    if dir == nil then return fail(bare.undone, spool_why) end
    local entries, list_why = Archive.list(dir .. "/stdin")
    local _, _ = Fs.remove_tree(dir)
    if entries == nil then
      return fail(bare.undone, trouble_of(file, dir .. "/stdin", tostring(list_why)))
    end
    return body(entries)
  end
  local reader, open_why = Archive.open(replay)
  if reader == nil then return fail(bare.undone, trouble_of(file, file, tostring(open_why))) end
  local entries, list_why = Archive.list(reader)
  if entries == nil then return fail(bare.undone, trouble_of(file, file, tostring(list_why))) end
  return body(entries)
end

--- A name written as [`bare.escape`] does with `named`: a backslash, tab,
--- newline or return as \\, \t, \n or \r and any other control byte as
--- \xHH, so a name never breaks a line or a column (`cosmic sql` escapes a
--- cell the same way). A byte that is no UTF-8 and a character that hides or
--- reorders text are \xHH too: the archive's maker chose the name.
local function escaped(text: string): string
  return bare.escape(text, { named = true, strict_utf8 = true })
end

------------------------------------------------------------------
-- list
------------------------------------------------------------------

local function list(file: string, as_json: boolean, to: verb.Io): Outcome
  return with_entries(file, to, function(entries: {Archive.Entry}): Outcome
    local text: string
    if as_json then
      local rows: mut {string} = {}
      for _, entry in ipairs(entries) do
        local row: mut {string: Json.Value} = {
          path = entry.path, type = entry.kind, size = entry.size,
          mode = string.format("%04o", entry.mode & 0xfff), mtime = entry.mtime,
        }
        if entry.linkpath ~= "" then row["linkpath"] = entry.linkpath end
        local encoded, encode_why = Json.encode(row)
        if encoded == nil then
          return fail(bare.undone, escaped(entry.path) .. ": " .. tostring(encode_why))
        end
        rows[#rows + 1] = encoded .. "\n"
      end
      text = table.concat(rows)
    else
      local lines: mut {string} = {}
      for _, entry in ipairs(entries) do
        local name = escaped(entry.path)
        if entry.linkpath ~= "" then name = name .. " -> " .. escaped(entry.linkpath) end
        lines[#lines + 1] = string.format("%s\t%d\t%04o\t%s", name, entry.size,
          entry.mode & 0xfff, entry.kind)
      end
      text = if #lines > 0 then (table.concat(lines, "\n") .. "\n") else "" end
    end
    local ok, out_why = to.out(text)
    if not ok then return fail(bare.undone, bare.lost(out_why)) end
    return fail(bare.ok, "")
  end)
end

------------------------------------------------------------------
-- extract
------------------------------------------------------------------

--- Whether `name` is `member` or lies under it.
local function under(name: string, member: string): boolean
  return name == member or String.starts_with(name, member .. "/")
end

--- What `extract` refuses for files that are in the way: how many, and
--- the first five.
local record Clashes
  mut count: integer
  first: mut {string}
end

-- How far `extract` has read its input: whether it stopped unpacking,
-- whether the input ended, and the Failure that ended it, if any.
local record Reading
  mut halted: boolean
  mut finished: boolean
  mut finish_why?: Failure
end

--- What `extract` gives [`Archive.extract`] to read: the archive's entries,
--- until a file in the way says that nothing will be written.
local class Watched is Archive.Reader
  --- The archive's next entry, looked at as it passes; nil at the end.
  advance: function(): Archive.Entry?
  reading: Reading
  clashes: Clashes

  function next(self): (Archive.Entry | false) | (nil, Failure)
    local reading = self.reading
    if reading.halted then return false end
    local entry = self.advance()
    if entry == nil then
      local why = reading.finish_why
      if why ~= nil then return nil, why end
      return false
    end
    -- Files are already in the way and nothing will be written: read
    -- on for the rest of the listing without unpacking any more.
    if self.clashes.count > 0 then
      reading.halted = true
      return false
    end
    return entry
  end

  --- Whatever ends the extraction, the input is read to its end and closed
  --- by [`extract_streamed`].
  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- The path under `dest` that writing `entry` would replace, if any: not
--- a directory it would only be put into.
local function clash_of(entry: Archive.Entry, dest: string, selected: function(string): boolean): string?
  local name = normal(entry.path)
  -- A path that escapes is for [`Archive.extract`] to refuse, by
  -- name; it is not looked up outside `dest` here.
  if name == "" or entry.path:sub(1, 1) == "/" or has_dotdot(entry.path) or
      not selected(entry.path) then
    return nil
  end
  local st, _ = sys.lstat(dest .. "/" .. name)
  if st ~= nil and not (st.kind == "dir" and entry.kind == "dir") then return name end
  return nil
end

local function note_clash(clashes: Clashes, name: string)
  clashes.count = clashes.count + 1
  if #clashes.first < 5 then clashes.first[#clashes.first + 1] = name end
end

local function overwrite_refusal(dest: string, clashes: Clashes): Outcome
  return fail(bare.failed, "would overwrite " .. plural.count(clashes.count, "existing path") .. " under " .. dest .. " (" ..
      table.concat(clashes.first, ", ") .. (if clashes.count > 5 then ", ..." else "" end) ..
      "); nothing written, use --force to replace")
end

--- `text` with each `from` in it read as `to`.
local function replaced(text: string, from: string, to: string): string
  local out: mut {string} = {}
  local at = 1
  while true do
    local start, stop = text:find(from, at, true)
    if start == nil or stop == nil then break end
    out[#out + 1] = text:sub(at, start - 1)
    out[#out + 1] = to
    at = stop + 1
  end
  out[#out + 1] = text:sub(at)
  return table.concat(out)
end

local function print_written(written: {string}, to: verb.Io): Outcome
  local lines: mut {string} = {}
  for _, name in ipairs(written) do
    lines[#lines + 1] = escaped(name)
  end
  local text = if #lines > 0 then (table.concat(lines, "\n") .. "\n") else "" end
  local ok, out_why = to.out(text)
  if not ok then return fail(bare.undone, bare.lost(out_why)) end
  return fail(bare.ok, "")
end

------------------------------------------------------------------
-- a staged extraction: a stream, all or nothing
------------------------------------------------------------------

--- One change to `dest` that moving a staged tree into it makes: a
--- path moved in (`rel`), replacing what a forced extraction finds
--- there (`replace`), or a directory the destination already holds
--- (`keep`) that takes the archive's time once what is in it has moved.
local record Step
  rel: string
  replace: boolean
  keep: boolean
  mtime: integer
  before: integer
  mut backup: string
end

--- The names in the directory `path`, sorted, and nil and why when it
--- cannot be read.
local function names_in(path: string): {string}?, string
  local entries, why = sys.readdir(path)
  if entries == nil then return nil, path .. ": " .. why end
  local names: mut {string} = {}
  for name in pairs(entries) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names, ""
end

--- Looks the staged tree `tree` over against `dest` -- what is there
--- now -- for everything a move into place would meet, and appends what
--- the move is to do to `steps`; nothing is moved. Returns nil, or a
--- refusal at that path: through a symlink the destination holds, onto
--- a directory, over a file, or over a device, a FIFO or a socket. The
--- stage refused each of those already, as a direct extraction would
--- ([`Archive.ExtractOptions`]' `resolve_in`): these are for a
--- destination that changed since, in their own words.
--- `rel` is the path in `tree` looked at, with all under it, "" for the top.
--- Checked, then moved: a file that appears at a path between this look
--- and [`apply_steps`]' rename of it is replaced without a refusal. That
--- stays -- only another process racing the extraction reaches it, and
--- holding the destination still would need a lock no reader honours.
local function plan_move(tree: string, dest: string, force: boolean, rel: string,
                         steps: mut {Step}, why_of: function(string): string): Outcome?
  local target = dest .. "/" .. rel
  local staged_mtime, before = 0, 0
  if rel ~= "" then
    local there, there_why, errno = sys.lstat(target)
    if there == nil then
      if errno ~= sys.ENOENT then return fail(bare.undone, target .. ": " .. there_why) end
      steps[#steps + 1] = { rel = rel, replace = false, keep = false, mtime = 0, before = 0, backup = "" }
      return nil
    end
    local staged, staged_why = sys.lstat(tree .. "/" .. rel)
    if staged == nil then return fail(bare.undone, tree .. "/" .. rel .. ": " .. staged_why) end
    if staged.kind ~= "dir" then
      if not force then
        -- Decided already from the listing; a path that appeared since is
        -- one more that would be overwritten.
        return fail(bare.failed, "would overwrite 1 existing path under " .. dest .. " (" ..
            rel .. "); nothing written, use --force to replace")
      elseif there.kind == "dir" then
        return fail(bare.undone, why_of(if staged.kind == "link" then ("archive: " .. target .. " is a directory") else
          (target .. ": Is a directory") end))
      end
      local special = if staged.kind == "file" then Fs.create_refusal(target) else nil end
      if special ~= nil then return fail(bare.undone, why_of(tostring(special))) end
      steps[#steps + 1] = { rel = rel, replace = true, keep = false, mtime = 0, before = 0, backup = "" }
      return nil
    end
    if there.kind == "link" then
      return fail(bare.undone, why_of("archive: refusing to write through a symlink: " .. rel .. "/"))
    elseif there.kind ~= "dir" then
      return fail(bare.undone, why_of("archive: " .. target .. " is not a directory"))
    end
    staged_mtime, before = staged.mtime, there.mtime
  end
  local names, list_why = names_in(if rel == "" then tree else tree .. "/" .. rel end)
  if names == nil then return fail(bare.undone, list_why) end
  for _, name in ipairs(names) do
    local trouble = plan_move(tree, dest, force, if rel == "" then name else rel .. "/" .. name end, steps, why_of)
    if trouble ~= nil then return trouble end
  end
  if rel ~= "" then
    steps[#steps + 1] = { rel = rel, replace = false, keep = true, mtime = staged_mtime, before = before, backup = "" }
  end
  return nil
end

--- How a move ended: `outcome` holds a complaint when it failed, and
--- `whole` is false when a failed move could not be entirely undone.
local record Moved
  outcome: Outcome
  whole: boolean
end

--- Takes what a failed move put in place at new paths (`moved`) out of
--- `dest`: the paths of `written` at or under one of them, and their
--- directories. A directory that also holds what another extraction put
--- there stays, with that; an empty one goes, though another may count on
--- it. Returns whether all else went.
---
--- `written` has the archive's spellings. Where the disk takes two for one directory (`a/x` and `A/y`), `moved` has the
--- stage's alone, so the others are known by the directory they lead to.
local function take_out(dest: string, moved: {string: boolean}, written: {string}): boolean
  local ours: mut {string: boolean} = {}
  -- What each path leads to, "" for no directory.
  local led: mut {string: string} = {}
  local function directory(path: string): string
    local known = led[path]
    if known ~= nil then return known end
    local st, _ = sys.lstat(dest .. "/" .. path)
    local id = if st ~= nil and st.kind == "dir" then ("%d:%d"):format(st.dev, st.ino) else "" end
    led[path] = id
    return id
  end
  local places: mut {string: boolean} = {}
  for path in pairs(moved) do
    -- A file moved into a directory the destination holds has no moved directory to be known by.
    ours[path] = true
    local id = directory(path)
    if id ~= "" then places[id] = true end
  end
  for _, name in ipairs(written) do
    -- `name` and the directories above it, up to the path that was moved.
    local above: mut {string} = {}
    local at: string? = name
    while at ~= nil do
      above[#above + 1] = at
      if moved[at] == true or places[directory(at)] == true then
        for _, path in ipairs(above) do
          ours[path] = true
        end
        break
      end
      at = at:match("^(.*)/")
    end
  end
  local paths: mut {string} = {}
  for path in pairs(ours) do
    paths[#paths + 1] = path
  end
  -- What is in a directory goes before it.
  table.sort(paths, function(a: string, b: string): boolean return a > b end)
  local whole = true
  for _, path in ipairs(paths) do
    local full = dest .. "/" .. path
    local st, _ = sys.lstat(full)
    if st ~= nil and st.kind == "dir" then
      local gone, _, errno = sys.rmdir(full)
      whole = whole and (gone == true or errno == sys.ENOTEMPTY or errno == sys.EEXIST)
    elseif st ~= nil then
      local gone, _ = sys.unlink(full)
      whole = whole and gone == true
    end
  end
  return whole
end

--- Does `steps`, moving each staged path from `tree` to `dest`, an
--- existing file or link it replaces going aside under `aside` first.
--- A directory that appeared at a target since it was planned, as from
--- another extraction, is moved into: `plan` appends the steps for that
--- path anew. On a failure every step done is undone: `written` names
--- what was unpacked, for [`take_out`].
local function apply_steps(tree: string, dest: string, aside: string, steps: mut {Step}, written: {string},
                           plan: function(string, mut {Step}): Outcome?, why_of: function(string): string): Moved
  local done = 0
  -- The directories something was moved in or out of, by path in `dest`: their times have changed.
  local touched: mut {string: boolean} = {}
  local trouble: Outcome?
  -- False once a file put aside could not be put back: the caller then keeps the stage, which holds it.
  local whole = true
  while done < #steps do
    local slot = done + 1
    local step = assert(steps[slot], "a slot up to #steps holds a step")
    local from, target = tree .. "/" .. step.rel, dest .. "/" .. step.rel
    if step.keep then
      local _, _ = Fs.set_mtime(target, step.mtime)
    else
      local inside = step.rel:match("^(.*)/") or ""
      if step.replace then
        local _, _ = sys.mkdir(aside)
        step.backup = aside .. "/" .. tostring(slot)
        local moved, why = Fs.rename(target, step.backup)
        if not moved then
          -- A rename names the staged path it moved from: read as `dest`'s.
          trouble = fail(bare.undone, why_of(tostring(why)))
          break
        end
        touched[inside] = true
      end
      local moved, why = Fs.rename(from, target)
      if moved then touched[inside] = true end
      if not moved and not step.replace and (why.errno == sys.ENOTEMPTY or why.errno == sys.EEXIST) then
        local anew: mut {Step} = {}
        local refused = plan(step.rel, anew)
        if refused ~= nil then
          trouble = refused
          break
        end
        table.remove(steps, slot)
        for offset, added in ipairs(anew) do
          table.insert(steps, done + offset, added)
        end
        continue
      end
      if not moved then
        trouble = fail(bare.undone, why_of(tostring(why)))
        if step.replace then
          local restored, _ = Fs.rename(step.backup, target)
          whole = restored == true
        end
        break
      end
    end
    done = slot
  end
  if trouble == nil then return { outcome = fail(bare.ok, ""), whole = true } end
  local moved: mut {string: boolean} = {}
  for slot = 1, done do
    local step = assert(steps[slot], "a step was made for each slot done")
    if not step.keep and not step.replace then moved[step.rel] = true end
  end
  whole = take_out(dest, moved, written) and whole
  for slot = 1, done do
    local step = assert(steps[slot], "a step was made for each slot done")
    if step.replace then
      local restored, _ = Fs.rename(step.backup, dest .. "/" .. step.rel)
      whole = whole and restored == true
    end
  end
  -- Last, since each path put back or taken out changes its directory's time. A directory whose own step was not reached
  -- may hold some that were.
  for slot, step in ipairs(steps) do
    if step.keep and (slot <= done or touched[step.rel] == true) then
      local _, _ = Fs.set_mtime(dest .. "/" .. step.rel, step.before)
    end
  end
  return { outcome = trouble, whole = whole }
end

--- The caps `extract` passes to [`Archive.extract`]: `--max-bytes` and `--max-entry-bytes`, or its defaults
--- where nil.
local record Limits
  max_bytes?: integer
  max_entry_bytes?: integer
end

--- Makes the directory `dest` and says whether this process did: it did not
--- where something is there, or where it cannot be made, which is for the
--- caller to meet and say. The directories above it may be made even so:
--- all of `n/.` is, as mkdir takes no name that ends in a dot.
local function made_new(dest: string): boolean
  local there, _, errno = sys.lstat(dest)
  if there ~= nil or errno ~= sys.ENOENT then return false end
  local parents, _ = Fs.mkdirs(Fs.dirname(dest))
  if not parents then return false end
  local made, _ = sys.mkdir(dest)
  return made == true
end

--- An archive read once, as it arrives: unpacked into a staging
--- directory inside `dest`, with every check `extract` makes of a file
--- made as the members go by, and moved into place only when the stream
--- has ended cleanly and every check passed. A failure removes the
--- staging directory, and `dest` too where [`made_new`] made it and
--- nothing else is in it, and leaves what `dest` held as it was. The
--- directories above a `dest` made here stay, since another extraction may
--- be about to use them.
---
--- What stays non-atomic: the move is one rename per path, and
--- a move that fails partway is undone (where that fails too, the staging
--- directory stays, with the replaced files), but a process killed in the
--- middle of one leaves the paths moved so far, and a staging directory
--- named `.cosmic-extract-*` to remove. The kernel has no rename of many
--- paths at once, and journalling the move would cost more than a kill
--- at that instant is worth. A kill before the move leaves only the
--- staging directory.
local function extract_streamed(file: string, source: Stream.Reader, dest: string, force: boolean,
                                wanted: {string}, selected: function(string): boolean, limits: Limits,
                                to: verb.Io): Outcome
  local reader, open_why = Archive.open(source)
  if reader == nil then return fail(bare.undone, trouble_of(file, file, tostring(open_why))) end
  local inner: Archive.Reader = reader

  local made = false
  local function undo_made()
    -- Refused, and rightly, where another extraction is using it.
    if made then local _, _ = sys.rmdir(dest) end
  end
  local found_stage: string?
  local tries = 0
  while found_stage == nil do
    tries = tries + 1
    made = made_new(dest)
    local dest_made, dest_why = Fs.mkdirs(dest)
    if not dest_made then
      local _, _ = inner:close()
      return fail(bare.undone, trouble_of(file, file, tostring(dest_why)))
    end
    local made_stage, stage_why, errno = sys.mkdtemp(dest .. "/.cosmic-extract-XXXXXX")
    -- Gone again: the extraction that made it failed, and removed it. It
    -- is made anew. The tries end, for a directory that is there and takes
    -- nothing says ENOENT too (/proc, a working directory that was removed).
    if made_stage == nil and (errno ~= sys.ENOENT or tries == 100) then
      local _, _ = inner:close()
      undo_made()
      return fail(bare.undone, trouble_of(file, file, dest .. ": " .. stage_why))
    end
    found_stage = made_stage
  end
  local stage: string = found_stage
  local tree = stage .. "/tree"
  local function give_up(outcome: Outcome): Outcome
    local _, _ = Fs.remove_tree(stage)
    undo_made()
    return outcome
  end
  --- A message from the staged tree, as it would read of `dest`.
  local function why_of(message: string): string
    return trouble_of(file, file, replaced(message, tree, dest))
  end

  -- What the whole listing tells: which members were seen, and the
  -- files in the way. Read as the entries pass; the entries are not kept.
  local found: mut {integer: boolean} = {}
  local clashes: Clashes = { count = 0, first = {} }
  local reading: Reading = { halted = false, finished = false }
  local function record(entry: Archive.Entry)
    local name = normal(entry.path)
    for slot, member in ipairs(wanted) do
      if found[slot] ~= true and under(name, member) then found[slot] = true end
    end
    if not force then
      local clash = clash_of(entry, dest, selected)
      if clash ~= nil then note_clash(clashes, clash) end
    end
  end
  local function advance(): Archive.Entry?
    if reading.finished then return nil end
    local entry, why = inner:next()
    if entry == nil then
      reading.finished, reading.finish_why = true, why
      return nil
    end
    if entry == false then
      reading.finished = true
      return nil
    end
    record(entry)
    return entry
  end
  local watched: Watched = { advance = advance, reading = reading, clashes = clashes }

  local written, extract_why = Archive.extract(watched, tree, {
    links = "create",
    filter = selected,
    resolve_in = dest,
    max_bytes = limits.max_bytes,
    max_entry_bytes = limits.max_entry_bytes,
  })
  -- The rest of the stream, as [`Archive.list`] would have read it whole
  -- before anything was written: its trouble comes first.
  while advance() ~= nil do end
  local _, _ = inner:close()
  local finish_why = reading.finish_why
  if finish_why ~= nil then
    return give_up(fail(bare.undone, trouble_of(file, file, tostring(finish_why))))
  end
  local missing: mut {string} = {}
  for slot, member in ipairs(wanted) do
    if found[slot] ~= true then missing[#missing + 1] = member end
  end
  if #missing > 0 then
    return give_up(fail(bare.failed, named(file) .. ": no such member: " .. table.concat(missing, ", ")))
  end
  if clashes.count > 0 then return give_up(overwrite_refusal(dest, clashes)) end
  if written == nil then return give_up(fail(bare.undone, why_of(tostring(extract_why)))) end

  local steps: mut {Step} = {}
  local function plan(rel: string, into: mut {Step}): Outcome?
    return plan_move(tree, dest, force, rel, into, why_of)
  end
  local trouble = plan("", steps)
  if trouble ~= nil then return give_up(trouble) end
  local moved = apply_steps(tree, dest, stage .. "/aside", steps, written, plan, why_of)
  if moved.outcome.why ~= "" then
    if not moved.whole then
      return fail(bare.undone, moved.outcome.why .. "; the move could not be entirely undone: " .. dest ..
          " holds what is left of it, and " .. stage .. "/aside the replaced files that were not put back")
    end
    return give_up(moved.outcome)
  end
  local _, _ = Fs.remove_tree(stage)
  return print_written(written, to)
end

local function extract(file: string, dest: string, force: boolean, members: {string}, limits: Limits,
                       to: verb.Io): Outcome
  local wanted: mut {string} = {}
  for _, member in ipairs(members) do
    local name = normal(member)
    if name == "" then
      return fail(bare.refused, "extract: an empty member name; " .. Flags.usage(Verb, "cosmic archive", { "extract" }))
    end
    wanted[#wanted + 1] = name
  end
  local function selected(name: string): boolean
    if #wanted == 0 then return true end
    for _, member in ipairs(wanted) do
      if under(normal(name), member) then return true end
    end
    return false
  end
  return with_archive(file, to, function(path: string): Outcome
    -- A directory made here holds nothing to replace, so where no member
    -- is named there is nothing to look for, and a compressed tar is
    -- decompressed once. Opened first, so that a file that is no archive
    -- makes no directory.
    if #wanted == 0 then
      local reader, open_why = Archive.open(path)
      if reader == nil then return fail(bare.undone, trouble_of(file, path, tostring(open_why))) end
      if made_new(dest) then
        local written, new_why = Archive.extract(reader, dest, {
          links = "create",
          max_bytes = limits.max_bytes,
          max_entry_bytes = limits.max_entry_bytes,
        })
        if written ~= nil then return print_written(written, to) end
        -- Only a directory nothing was written in goes. Those made above
        -- it stay, since another extraction may be about to use them.
        local _, _ = sys.rmdir(dest)
        return fail(bare.undone, trouble_of(file, path, tostring(new_why)))
      end
      local _, _ = reader:close()
    end
    -- One look first, for what a walk that writes would find too late:
    -- a member that is not in the archive, and files it would replace.
    local entries, why = Archive.list(path)
    if entries == nil then return fail(bare.undone, trouble_of(file, path, tostring(why))) end
    local missing: mut {string} = {}
    for _, member in ipairs(wanted) do
      local found = false
      for _, entry in ipairs(entries) do
        if under(normal(entry.path), member) then
          found = true
          break
        end
      end
      if not found then missing[#missing + 1] = member end
    end
    if #missing > 0 then
      return fail(bare.failed, named(file) .. ": no such member: " .. table.concat(missing, ", "))
    end
    if not force then
      local clashes: Clashes = { count = 0, first = {} }
      for _, entry in ipairs(entries) do
        local clash = clash_of(entry, dest, selected)
        if clash ~= nil then note_clash(clashes, clash) end
      end
      if clashes.count > 0 then return overwrite_refusal(dest, clashes) end
    end
    -- No rollback: [`Archive.extract`] streams entries out as it reads
    -- them, so a refusal partway (an escaping link, a path through a
    -- symlink, a corrupt body) leaves the entries before it written.
    -- A file is read twice here (the look above, then this), and an
    -- archive that arrives as a stream is staged instead
    -- ([`extract_streamed`]); a file, which is the caller's own, keeps
    -- `tar -x`'s way of extracting into a directory that already holds
    -- files, with only what a look at the listing can settle first (a
    -- missing member, an overwrite) checked before anything is written.
    local written, extract_why = Archive.extract(path, dest, {
      links = "create",
      filter = selected,
      max_bytes = limits.max_bytes,
      max_entry_bytes = limits.max_entry_bytes,
    })
    if written == nil then
      return fail(bare.undone, trouble_of(file, path, tostring(extract_why)))
    end
    return print_written(written, to)
  end, function(source: Stream.Reader): Outcome
    return extract_streamed(file, source, dest, force, wanted, selected, limits, to)
  end)
end

------------------------------------------------------------------
-- create
------------------------------------------------------------------

--- One thing to archive: its name in the archive and where it is.
local record Item
  name: string
  full: string
  kind: sys.Kind
  mode: integer
  mtime: integer
  size: integer
  mut target: string
end

--- The items for the paths given, by name, sorted, and nil and an
--- outcome when one cannot be archived.
local function gather(paths: {string}, skip_file: string?): {Item}?, Outcome
  local by_name: mut {string:Item} = {}
  local skip_name = if skip_file ~= nil then Fs.basename(skip_file):lower() else "" end
  local skip_any = skip_name:find("[\x80-\xff]") ~= nil
  -- The paths given that were the output file itself, left out of the archive.
  local left_out: mut {string} = {}
  local function add(name: string, full: string): Outcome?
    local st, why = sys.lstat(full)
    if st == nil then return fail(bare.undone, full .. ": " .. why) end
    local item: Item = { name = name, full = full, kind = st.kind, mode = st.mode & 0x1ff,
      mtime = st.mtime, size = st.size, target = "" }
    if st.kind == "file" then
      -- Resolving costs some four system calls, so a path is resolved only where its last name can be the output's.
      -- A file system may ignore the case and the Unicode form of a name: lower() settles the first for ASCII, and
      -- where the output's name has other bytes every path is resolved.
      if skip_file ~= nil and (skip_any or Fs.basename(full):lower() == skip_name) then
        local same, _ = Fs.absolute(full)
        if same == skip_file then
          left_out[#left_out + 1] = full
          return nil
        end
      end
    elseif st.kind == "link" then
      local target, target_why = Fs.readlink(full)
      if target == nil then return fail(bare.undone, tostring(target_why)) end
      item.target = target
    elseif st.kind ~= "dir" then
      return fail(bare.undone, full .. ": neither a file, a directory nor a symlink")
    end
    by_name[name] = item
    return nil
  end
  for _, given in ipairs(paths) do
    local name = normal(given)
    -- `.` is the working directory itself: its contents, named from it.
    local root = name == ""
    if not root then
      local trouble = add(name, given)
      if trouble ~= nil then return nil, trouble end
    end
    local rooted_status, _ = Fs.status(given)
    local rooted = rooted_status ~= nil and rooted_status.is_dir
    local added = by_name[name]
    if (root and rooted == true) or (not root and added ~= nil and added.kind == "dir") then
      local record Seen
        relative: string
        kind: string
      end
      local seen: mut {Seen} = {}
      local odd: mut {string} = {}
      local listed, walk_why = Fs.walk(given, { skip = function(relative: string, _bare: string, kind: Fs.Kind): boolean
        if kind == "dir" or kind == "link" then
          seen[#seen + 1] = { relative = relative, kind = kind }
        elseif kind ~= "file" and odd[1] == nil then
          -- A fifo, a socket or a device: [`Fs.walk`] lists only files,
          -- directories and links, so it is met here or not at all.
          odd[1] = relative
        end
        return false
      end })
      if listed == nil then return nil, fail(bare.undone, tostring(walk_why)) end
      local stray = odd[1]
      if stray ~= nil then
        return nil, fail(bare.undone, given .. "/" .. stray .. ": neither a file, a directory nor a symlink")
      end
      for _, relative in ipairs(listed) do
        seen[#seen + 1] = { relative = relative, kind = "file" }
      end
      for _, pair in ipairs(seen) do
        local sub = add(if root then pair.relative else name .. "/" .. pair.relative end, given .. "/" .. pair.relative)
        if sub ~= nil then return nil, sub end
      end
    end
  end
  local names: mut {string} = {}
  for name in pairs(by_name) do
    names[#names + 1] = name
  end
  table.sort(names)
  local own_output = left_out[1]
  if #names == 0 and own_output ~= nil then
    return nil, fail(bare.undone, own_output .. ": the archive being written is the only path given, and it is left out of itself; " ..
        "name a file or directory to put in it")
  end
  local items: mut {Item} = {}
  for _, name in ipairs(names) do
    local item = assert(by_name[name], "the names are the keys of by_name")
    items[#items + 1] = item
  end
  return items, fail(bare.ok, "")
end

--- `item`, a file, added to `writer` as the one body it was when its size was read.
local function add_file(writer: Stream.ArchiveWriter, item: Item): boolean, string
  local body, why = Stream.open(item.full)
  if body == nil then return false, tostring(why) end
  local ok, added = writer:add_file(item.name, body, { mode = item.mode, mtime = item.mtime, size = item.size })
  -- A tar reads only the size it was given, so a file that grew since
  -- it was stat'd has bytes past it that would be silently dropped; a
  -- zip has read to the end and refused it already.
  local more: string | false = false
  local more_why = ""
  if ok then
    local got, got_why = body:read(1)
    if got == nil then more_why = tostring(got_why) else more = got end
  end
  -- A writer does not close its body.
  local _, _ = body:close()
  if not ok then return false, tostring(added) end
  if more_why ~= "" then return false, item.full .. ": " .. more_why end
  if more is string and more ~= "" then
    return false, item.full .. ": grew past " .. plural.count(item.size, "byte") .. " as it was read"
  end
  return true, ""
end

local function create(out: string, paths: {string}, reproducible: boolean, force: boolean, to: verb.Io): Outcome
  local format, format_why = Archive.format_of(out)
  if format == nil then return fail(bare.refused, bare_message(tostring(format_why))) end
  -- The words are checked before any file is looked at: what they name does not change how they are refused.
  for _, given in ipairs(paths) do
    if given == "" then
      return fail(bare.refused, "create: an empty path; " .. Flags.usage(Verb, "cosmic archive", { "create" }))
    end
    if given:sub(1, 1) == "/" or has_dotdot(given) then
      return fail(bare.refused, given .. ": an absolute path or one with .. would extract outside its " ..
          "directory; run from the directory it is under")
    end
  end
  -- Looked for, then written: a file that appears between the two is replaced, as `extract`'s own look leaves it.
  local there, _ = sys.lstat(out)
  if there ~= nil and not force then
    return fail(bare.failed, "would overwrite " .. out .. "; nothing written, use --force to replace")
  end
  local skip_file: string?
  local present_status, _ = Fs.status(out)
  local present = present_status ~= nil and present_status.exists
  if present == true then
    local resolved, _ = Fs.absolute(out)
    skip_file = resolved
  end
  local items, trouble = gather(paths, skip_file)
  if items == nil then return trouble end
  local packed: {Item} = items
  -- Created only once the items are gathered: its temporary neighbor
  -- would otherwise be gathered with them.
  local writer, writer_why = Archive.create(out, { deterministic = reproducible })
  if writer == nil then return fail(bare.undone, bare_message(tostring(writer_why))) end
  for _, item in ipairs(packed) do
    local ok, why = true, ""
    if item.kind == "dir" then
      local made, made_why = writer:add_dir(item.name, { mode = item.mode, mtime = item.mtime })
      if not made then ok, why = false, tostring(made_why) end
    elseif item.kind == "link" then
      local made, made_why = writer:add_symlink(item.name, item.target, { mtime = item.mtime })
      if not made then ok, why = false, tostring(made_why) end
    else
      local made, made_why = add_file(writer, item)
      if not made then ok, why = false, made_why end
    end
    if not ok then
      local _, _ = writer:abort()
      return fail(bare.undone, item.full .. ": " .. why)
    end
  end
  local closed, close_why = writer:close()
  if not closed then return fail(bare.undone, out .. ": " .. tostring(close_why)) end
  local lines: mut {string} = {}
  for _, item in ipairs(packed) do
    lines[#lines + 1] = escaped(item.name)
  end
  local ok, out_why = to.out(if #lines > 0 then (table.concat(lines, "\n") .. "\n") else "" end)
  if not ok then return fail(bare.undone, bare.lost(out_why)) end
  return fail(bare.ok, "")
end

------------------------------------------------------------------
-- the verb
------------------------------------------------------------------

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  stdin = bare.stdin,
}

--- Runs the subcommand Flags.dispatch read (`read`), reading and writing through `to`: returns the exit code: 0
--- done, 1 a member that is not there or files that would be overwritten, 2 a command line it refuses, 5 a name JSON cannot hold or a file it
--- cannot read, pack, unpack or write.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("archive", to.err)
  local action = read.path[1] or ""
  local refuser = Flags.refuser(Verb, "cosmic archive", complain)
  -- A subcommand's own refusals are labeled as Flags.dispatch labels its refusals of the subcommand's options.
  local function refuse(why: string): integer return refuser(action .. ": " .. why, action) end
  local flags = read.line
  local words = flags.words
  local outcome: Outcome
  if action == "list" then
    if #words ~= 1 then
      return refuse("give one file, or - for standard input")
    end
    if words[1] == "" then
      return refuse(bare.empty_file)
    end
    outcome = list(words[1], flags.set["--json"] == true, to)
  elseif action == "extract" then
    local archive_file = words[1]
    if archive_file == nil then
      return refuse("give a file, or - for standard input")
    end
    if archive_file == "" then
      return refuse(bare.empty_file)
    end
    local members: mut {string} = {}
    for slot = 2, #words do
      members[#members + 1] = words[slot]
    end
    local into = flags.values["-C"]
    -- An empty directory (`-C "$unset"`) would put each member under `/`.
    if into == "" then return refuse("-C: an empty directory name") end
    outcome = extract(archive_file, into or ".", flags.set["--force"] == true, members,
      { max_bytes = flags.integers["--max-bytes"], max_entry_bytes = flags.integers["--max-entry-bytes"] }, to)
  else
    local output = words[1]
    if #words < 2 or output == nil then
      return refuse("give an output file and at least one path")
    end
    if output == "" then return refuse(bare.empty_file) end
    local paths: mut {string} = {}
    for slot = 2, #words do
      paths[#paths + 1] = words[slot]
    end
    outcome = create(output, paths, flags.set["--reproducible"] == true, flags.set["--force"] == true, to)
  end
  if outcome.why ~= "" then complain(outcome.why) end
  return outcome.code
end

--- `cosmic archive list|extract|create ...`: returns the exit code, as [`run_read`] says.
--- `argv` is the command line, `archive` at slot 1. `io` is where the text is read and
--- written; the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("archive", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `archive` verb as [`cmd/cosmic/verb_list.tl`] lists it. Reads an archive
--- it is given, never the tree: not stale-checked.
verb.spec = {
  name = "archive",
  guide = "more quick tools",
  tests = { "cmd.cosmic.archive_test", "cmd.cosmic.archive_tool_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`archive` prints its listing or the paths it wrote, and exits 0 when done, 1 for a member that is not there or files it would overwrite, 2 for a command line it refused, 5 for a file it could not read, pack or write, a name JSON cannot hold, or an archive it refused to unpack.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/archive_test.tl)",
}

return verb
