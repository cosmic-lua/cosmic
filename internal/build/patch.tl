--- The patch applier: each vendored tree with its patch records applied,
--- written whole to a directory of its own.
---
--- This file is in the image fingerprint ([`internal.build.identity.record_fingerprint`]),
--- so an edit to it makes every tool that predates the fingerprint's `built_from`
--- row boot rather than rebuild itself, which a tool that cannot write the row
--- would do wrongly. This note is that edit.
---
---     cosmic --standalone internal/build/patch.tl <root> <cache>
---     cosmic --standalone internal/build/patch.tl --zig-lib <root> <lib> <out>
---
--- The second form writes zig's library directory with the records in `patch/zig-lib/` applied ([`Patch.zig_lib`]).
---
--- The first form prints one line for every `vendor/<name>/PIN` under `root`: `<name>`, a tab, and the path to the
--- directory holding `vendor/<name>` with every record under `patch/<name>/` applied in name order. That directory is
--- `<cache>/<name>-<key>`, where `<key>` hashes the patched tree itself: its directories, and each file's path,
--- permission bits and bytes as written. Because the path depends only on the contents, it is the same across
--- checkouts and across versions of this file that produce the same bytes. That lets zig's cache, which is keyed by
--- source path, compile each vendored file once for all of them. An existing directory at that path is reused as is;
--- a new directory is written beside it and renamed into place, so a directory at that name is always complete.
---
--- A record is a text file:
---
---     file: src/luaconf.h
---     note: why this edit exists
---     --- find
---     the exact bytes to replace
---     --- replace
---     the bytes to put there
---     --- end
---
--- The `---` prefix is the default fence. A record whose own bytes contain a fence line declares another fence with a
--- `fence: <token>` line first. Both blocks are exact bytes, each running to the line break before its closing fence.
--- The find block must match exactly once; zero or multiple matches are an error naming the record. A record holds
--- one edit and ends at its closing fence: anything after it is an error, not an ignored second edit. Only `.txt`
--- files in `patch/<name>/` are records.
---
--- The copy replaces the vendored tree whole rather than sitting beside it, because a quoted `#include` finds its
--- neighbour first and a half-applied patch would still build. It holds the tree's directories and regular files
--- (0755 if its owner can execute it and 0644 otherwise). Links and other entries are not upstream source and are
--- left out.
---
--- This file's own source is not in any key. An edit to this file that writes the same trees (a comment or a
--- refactor) keeps every tree name unchanged, so zig does not recompile vendor/. An edit that changes a tree's bytes
--- gives that tree a new name. Every byte written under a tree's name is determined by the [`Tree`] that its key
--- hashes, so any change to how a tree is written must go through that record to reach disk. Because this file is in
--- the image fingerprint (internal/build/work.tl), an edit still boots the tool.
---
--- This module runs standalone against the running binary's own standard library, never the tree it sits in, like
--- [`internal/build/zig.tl`], which runs it before every `zig build`. Because of that, it requires `cosmic.*` modules
--- only.
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Log = require("cosmic.log")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local String = require("cosmic.string")

local record Patch
  --- A parsed record. `note` holds the value of its `note:` line. `find_at` and `replace_at` are where the find and
  --- replace blocks start in the record's text (the byte after each fence's line).
  record Record
    file: string
    note: string
    find: string
    replace: string
    find_at: integer
    replace_at: integer
  end
end

local log = Log.new("patch")

--- A line found in a record: its value (a header's value), where the line starts, and where the next line starts.
local record Line
  value: string
  start: integer
  after: integer
end

--- Returns the `key: value` line at `at` in `text`, or nil if there is no `key: value` line there.
local function header(text: string, at: integer, key: string): Line?
  local eol = text:find("\n", at, true)
  if eol == nil then
    return nil
  end
  local line = text:sub(at, eol - 1)
  local prefix = key .. ": "
  if not String.starts_with(line, prefix) then
    return nil
  end
  return { value = line:sub(#prefix + 1), start = at, after = eol + 1 }
end

--- Returns the first line from `at` on that is exactly `fence` and `word`, or nil if no line matches.
local function fence_line(text: string, at: integer, fence: string,
                          word: string): Line?
  local wanted = fence .. " " .. word
  local from = at
  while from <= #text do
    local eol = text:find("\n", from, true)
    local last = if eol == nil then #text else eol - 1 end
    if text:sub(from, last) == wanted then
      return { value = wanted, start = from, after = last + 2 }
    end
    if eol == nil then
      break
    end
    from = eol + 1
  end
  return nil
end

--- Parses the record `text`, using `name` in error messages. What this function accepts as a record decides the TODOs
--- lang.todo_scan keeps from a record, so changing that bumps internal/build/work.tl's `version`.
function Patch.parse(text: string, name: string): Patch.Record?, string
  local at = 1
  local fence = "---"
  if text:sub(1, 7) == "fence: " then
    local given = header(text, at, "fence")
    if given == nil then
      return nil, name .. ": expected a 'fence: ' line"
    end
    fence, at = given.value, given.after
  end
  local file = header(text, at, "file")
  if file == nil then
    return nil, name .. ": expected a 'file: ' line"
  end
  local note = header(text, file.after, "note")
  if note == nil then
    return nil, name .. ": expected a 'note: ' line"
  end
  if note.value == "" then
    return nil, name .. ": the note says nothing"
  end
  local find = fence_line(text, note.after, fence, "find")
  if find == nil then
    return nil, name .. ": no '" .. fence .. " find' line"
  end
  local replace = fence_line(text, find.after, fence, "replace")
  if replace == nil then
    return nil, name .. ": no '" .. fence .. " replace' line"
  end
  local finish = fence_line(text, replace.after, fence, "end")
  if finish == nil then
    return nil, name .. ": no '" .. fence .. " end' line"
  end
  if finish.after <= #text then
    return nil, name .. ": text after the '" .. fence .. " end' line; a record holds one edit, so put another in a record of its own"
  end
  -- Each block runs to the line break before its closing fence: that
  -- break belongs to the fence, not to the bytes.
  if replace.start == find.after then
    return nil, name .. ": the find block is empty"
  end
  local replaced = ""
  if finish.start > replace.after then
    replaced = text:sub(replace.after, finish.start - 2)
  end
  return { file = file.value, note = note.value,
    find = text:sub(find.after, replace.start - 2),
    replace = replaced, find_at = find.after, replace_at = replace.after }, ""
end

--- Returns `source` with the single match of `record` replaced. Returns nil and an error message if `record` does not
--- match exactly once. `name` names the record.
function Patch.apply(source: string, record: Patch.Record,
                     name: string): string?, string
  local first = source:find(record.find, 1, true)
  local matches = 0
  local at = first
  while at ~= nil do
    matches = matches + 1
    at = source:find(record.find, at + 1, true)
  end
  if first == nil or matches ~= 1 then
    return nil, name .. ": found " .. tostring(matches) .. " matches in " ..
      record.file .. ", wanted exactly 1"
  end
  return source:sub(1, first - 1) .. record.replace ..
    source:sub(first + #record.find), ""
end

--- One file a patched tree is made of, as it was read: its path (under
--- the vendored tree, or under the root for a record), the permission
--- bits it is written with, and its bytes.
local record Input
  path: string
  mode: integer
  data: string
end

--- All inputs to a patched tree: the vendored tree's directories and regular files in path order, and its records in
--- name order. Each byte is read once, so the tree's name ([`key_of`]) and what is written under it ([`write_tree`])
--- are of the same bytes whatever changes meanwhile.
local record Inputs
  dirs: mut {string}
  files: mut {Input}
  records: mut {Input}
end

--- Appends to `inputs` all directories and regular files under `dir`, which is `relative` under the vendored tree,
--- never following a link. Includes nothing else, such as a link or a device, which is not upstream source.
local function read_dir(dir: string, relative: string, inputs: Inputs): boolean, string
  local names, trouble = Fs.list(dir)
  if names == nil then
    return false, tostring(trouble)
  end
  for _, entry in ipairs(names) do
    local path = dir .. "/" .. entry
    local under = entry
    if relative ~= "" then
      under = relative .. "/" .. entry
    end
    local st, st_trouble = sys.lstat(path)
    if st == nil then
      return false, path .. ": " .. st_trouble
    end
    if st.kind == "dir" then
      inputs.dirs[#inputs.dirs + 1] = under
      local read, read_trouble = read_dir(path, under, inputs)
      if not read then
        return false, read_trouble
      end
    elseif st.kind == "file" then
      local data, read_trouble = Fs.read(path)
      if data == nil then
        return false, tostring(read_trouble)
      end
      -- Keeps only whether the owner may execute the file, as git does. The other bits depend on the umask of whoever
      -- checked the tree out, and would give one tree several keys.
      local mode = if (st.mode & 0x40) ~= 0 then 0x1ed else 0x1a4 end
      inputs.files[#inputs.files + 1] = { path = under, mode = mode, data = data }
    end
  end
  return true, ""
end

--- Reads the inputs for `name`'s patched tree under `root`. The records are every `.txt` file in `patch/<name>/`, or
--- none if that directory does not exist.
local function read_inputs(root: string, name: string): Inputs?, string
  local inputs: Inputs = { dirs = {}, files = {}, records = {} }
  local read, trouble = read_dir(root .. "/vendor/" .. name, "", inputs)
  if not read then
    return nil, trouble
  end
  local dir = root .. "/patch/" .. name
  local present_status, present_trouble = Fs.status(dir)
  if present_status == nil then
    return nil, tostring(present_trouble)
  end
  local present = present_status.exists
  if not present then
    return inputs, ""
  end
  local names, list_trouble = Fs.list(dir)
  if names == nil then
    return nil, tostring(list_trouble)
  end
  for _, entry in ipairs(names) do
    if #entry > 4 and entry:sub(-4) == ".txt" then
      local data, data_trouble = Fs.read(dir .. "/" .. entry)
      if data == nil then
        return nil, tostring(data_trouble)
      end
      inputs.records[#inputs.records + 1] = {
        path = "patch/" .. name .. "/" .. entry, mode = 0, data = data }
    end
  end
  return inputs, ""
end

--- Opens `path` with `flags` (and `mode` if creating a file) and returns its descriptor. Returns nil and an error
--- message naming `path` if opening fails.
-- TODO: read, write and sync through an Fs.File, here and in what calls
-- this, once internal/ci/cosmic-driver.pin names a release whose Fs.File has write:
-- bin/zig runs this module on the pinned release.
local function opened(path: string, flags: integer, mode: integer): integer?, string
  local fd, why = sys.open(path, flags, mode)
  if fd == nil then return nil, path .. ": " .. why end
  return fd, ""
end

--- Writes `data` to a new file at `path` with exactly `mode`, and syncs
--- it, its mode included, before closing it.
-- Uses one fsync per file rather than one syncfs(2): it costs about half a second on a cold miss of every tree,
-- syncfs would wait on everything else dirty on the filesystem, and macOS has no syncfs(2).
local function write_synced(path: string, data: string,
                            mode: integer): boolean, string
  local fd, trouble = opened(path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, mode)
  if fd == nil then
    return false, trouble
  end
  local put, put_why = Stream.to_fd(fd):write(data)
  local ok, failure = put == true, if put then "" else tostring(put_why) end
  if ok then
    -- Its failure names the path already; the rest are prefixed below.
    local moded, mode_trouble = Fs.chmod(path, mode)
    if not moded then
      local _, _ = sys.close(fd)
      return false, tostring(mode_trouble)
    end
    local fsync_ok, fsync_why = sys.fsync(fd)
    ok, failure = fsync_ok == true, if fsync_ok then "" else fsync_why end
  end
  local closed, close_trouble = sys.close(fd)
  if ok and not closed then
    ok, failure = false, close_trouble
  end
  if not ok then
    return false, path .. ": " .. failure
  end
  return true, ""
end

--- Syncs the directory at `path`: its entries and its mode.
local function sync_dir(path: string): boolean, string
  local fd, trouble = opened(path, sys.O_RDONLY, 0)
  if fd == nil then
    return false, trouble
  end
  local synced, sync_why = sys.fsync(fd)
  local closed, close_why = sys.close(fd)
  if not synced then return false, path .. ": " .. sync_why end
  if not closed then return false, path .. ": " .. close_why end
  return true, ""
end

--- A patched tree ready to write, with every byte decided: each directory has its path under the tree and permission
--- bits, and each file has its path, permission bits, and patched bytes. [`key_of`] hashes all of it and
--- [`write_tree`] writes all of it and nothing else, so two trees with the same key have the same bytes, whatever
--- version of this file wrote them.
local record Tree
  dir_mode: integer
  dirs: {string}
  files: {Input}
end

--- The mode given to every directory in a tree, whatever the umask.
local dir_mode <const> = 0x1ed

--- Returns `inputs` with its records applied. Returns nil and an error message naming the record that failed if a
--- record fails.
local function patched(inputs: Inputs): Tree?, string
  local contents: mut {string:string} = {}
  for _, file in ipairs(inputs.files) do
    contents[file.path] = file.data
  end
  for _, input in ipairs(inputs.records) do
    local parsed, parse_trouble = Patch.parse(input.data, input.path)
    if parsed == nil then
      return nil, parse_trouble
    end
    local source = contents[parsed.file]
    if source == nil then
      return nil, input.path .. ": no file " .. parsed.file .. " to patch"
    end
    local applied, apply_trouble = Patch.apply(source, parsed, input.path)
    if applied == nil then
      return nil, apply_trouble
    end
    contents[parsed.file] = applied
  end
  local files: mut {Input} = {}
  for _, file in ipairs(inputs.files) do
    files[#files + 1] = { path = file.path, mode = file.mode, data = contents[file.path] or file.data }
  end
  return { dir_mode = dir_mode, dirs = inputs.dirs, files = files }, ""
end

--- Writes `tree` into `out`, which must not exist, and syncs every file
--- and directory it wrote. Modes are set outright, whatever the umask.
local function write_tree(tree: Tree, out: string): boolean, string
  local dirs: mut {string} = { out }
  for _, dir in ipairs(tree.dirs) do
    dirs[#dirs + 1] = out .. "/" .. dir
  end
  for _, dir in ipairs(dirs) do
    local made, trouble = Fs.mkdirs(dir)
    if not made then
      return false, tostring(trouble)
    end
    local moded, mode_trouble = Fs.chmod(dir, tree.dir_mode)
    if not moded then
      return false, tostring(mode_trouble)
    end
  end
  for _, file in ipairs(tree.files) do
    local path = out .. "/" .. file.path
    local written, write_trouble = write_synced(path, file.data, file.mode)
    if not written then
      return false, write_trouble
    end
  end
  for _, dir in ipairs(dirs) do
    local synced, sync_trouble = sync_dir(dir)
    if not synced then
      return false, sync_trouble
    end
  end
  return true, ""
end

--- Writes `vendor/<name>` under `root` into `out`, which must not exist,
--- with its records applied.
function Patch.tree(root: string, name: string, out: string): boolean, string
  local inputs, trouble = read_inputs(root, name)
  if inputs == nil then
    return false, trouble
  end
  local tree, patch_trouble = patched(inputs)
  if tree == nil then
    return false, patch_trouble
  end
  return write_tree(tree, out)
end

--- Returns the hash that names a patched tree. It hashes all of `tree` as it will be written: the directories'
--- permission bits, every directory, and every file with its permission bits and the hash of its patched bytes, in
--- path order. Neither the records nor the patching code enters the hash except through what they write, so an edit
--- to either that writes the same bytes produces the same key.
local function key_of(tree: Tree): string
  local lines: mut {string} = { "dirs " .. tostring(tree.dir_mode) .. "\n" }
  for _, dir in ipairs(tree.dirs) do
    lines[#lines + 1] = "dir " .. dir .. "\n"
  end
  for _, file in ipairs(tree.files) do
    lines[#lines + 1] = "file " .. file.path .. " " .. tostring(file.mode) ..
      " " .. Hash.hex_sha256(file.data) .. "\n"
  end
  return Hash.hex_sha256(table.concat(lines))
end

--- Records the current time as the last use of the tree at `dir`, as internal/build/zig.tl's [`Zig.mark_used`] does.
--- This module runs standalone on the bootstrap binary's standard library and requires no file from the tree.
local function mark_used(dir: string)
  local stamp = dir .. ".used"
  local fd, _ = sys.open(stamp, sys.O_WRONLY | sys.O_CREAT | sys.O_NOFOLLOW, 0x1a4)
  if fd ~= nil then local _, _ = sys.close(fd) end
  local now = Clock.now_ns() // Clock.seconds(1)
  local _, _ = sys.utimensat(stamp, nil, nil, now, 0)
end

--- Returns the directory under `cache` holding `name`'s patched tree, writing it there first if it does not exist
--- yet. Every file and directory of the tree is fsynced before it takes its name. On Darwin, a full device-cache
--- flush is requested too; the device still decides what reaches stable storage.
---
--- Before checking for the tree, this records its use by setting the modification time of a sibling `<dir>.used` file
--- to now. Each edit that changes a tree's bytes leaves the previous tree behind (tens of MB when every tree changes
--- at once). [`internal/build/retire.tl`] removes any tree that no run has dated for thirty days, and restores at
--- once a tree dated between its check and its removal. Failing to write the stamp is not an error.
function Patch.prepare(root: string, name: string, cache: string): string?, string
  local inputs, trouble = read_inputs(root, name)
  if inputs == nil then
    return nil, trouble
  end
  local tree, patch_trouble = patched(inputs)
  if tree == nil then
    return nil, patch_trouble
  end
  local dir = cache .. "/" .. name .. "-" .. key_of(tree)
  mark_used(dir)
  local present_status, present_trouble = Fs.status(dir)
  if present_status == nil then
    return nil, tostring(present_trouble)
  end
  local present = present_status.exists
  if present then
    return dir, ""
  end
  local made, made_trouble = Fs.mkdirs(cache)
  if not made then
    return nil, tostring(made_trouble)
  end
  local owned, own_trouble = Fs.scratch(cache)
  if owned == nil then return nil, tostring(own_trouble) end
  local holding <close> = owned
  local payload = holding.path .. "/payload"
  local written, write_trouble = write_tree(tree, payload)
  if not written then
    return nil, write_trouble
  end
  local host, host_trouble = sys.uname()
  if host == nil then return nil, host_trouble end
  if host.sysname == "Darwin" then
    -- F_FULLFSYNC needs a regular file. The held owner is on the
    -- payload's filesystem, even when the payload has no files.
    local flushed, flush_trouble = sys.full_fsync(holding.owner)
    if not flushed then return nil, holding.path .. "/owner: " .. flush_trouble end
  end
  local moved, move_trouble = Fs.rename(payload, dir)
  if not moved then
    -- Another build may have won the race; its tree is the same bytes.
    local raced, _ = Fs.status(dir)
    if raced ~= nil and raced.exists then
      return dir, ""
    end
    return nil, tostring(move_trouble)
  end
  -- Syncs the rename itself, so the next build finds the tree rather than writing it again. Best effort: the tree at
  -- its name is whole whether or not the rename lasts.
  local _, _ = sync_dir(cache)
  -- Records use again because the cache directory may not have existed for the first attempt.
  mark_used(dir)
  return dir, ""
end

--- Writes zig's library directory `lib` into `out` (which must not exist) with every record under
--- `root/patch/zig-lib/` applied in name order. Each `file:` is a path under `lib`; this is what bin/zig points zig
--- at (internal/build/zig.tl's `patched_lib`). The copy uses `cp -Rp` ([`Fs.copy_tree`]) into a scratch directory
--- beside `out` and renames it into place whole, so `out` is always a whole patched library. If another build puts a
--- library there first, that copy is kept.
function Patch.zig_lib(root: string, lib: string, out: string): boolean, string
  local dir = root .. "/patch/zig-lib"
  local names, list_trouble = Fs.list(dir)
  if names == nil then
    return false, tostring(list_trouble)
  end
  local cache = Fs.dirname(out)
  local owned, own_trouble = Fs.scratch(cache)
  if owned == nil then return false, tostring(own_trouble) end
  local holding <close> = owned
  local payload = holding.path .. "/payload"
  local copied, copy_trouble = Fs.copy_tree(lib, payload)
  if not copied then
    return false, tostring(copy_trouble)
  end
  for _, entry in ipairs(names) do
    if #entry > 4 and entry:sub(-4) == ".txt" then
      local name = "patch/zig-lib/" .. entry
      local text, text_trouble = Fs.read(dir .. "/" .. entry)
      if text == nil then
        return false, tostring(text_trouble)
      end
      local parsed, parse_trouble = Patch.parse(text, name)
      if parsed == nil then
        return false, parse_trouble
      end
      local path = payload .. "/" .. parsed.file
      local st, _ = sys.lstat(path)
      if st == nil or st.kind ~= "file" then
        return false, name .. ": no file " .. parsed.file .. " to patch"
      end
      local source, read_trouble = Fs.read(path)
      if source == nil then
        return false, tostring(read_trouble)
      end
      local applied, apply_trouble = Patch.apply(source, parsed, name)
      if applied == nil then
        return false, apply_trouble
      end
      -- Removes the file first so writing a fresh file succeeds even if the copy is read-only.
      local removed, remove_trouble = Fs.remove(path)
      if not removed then
        return false, tostring(remove_trouble)
      end
      local written, write_trouble = write_synced(path, applied, st.mode & 0x1ff)
      if not written then
        return false, write_trouble
      end
    end
  end
  local moved, move_trouble = Fs.rename(payload, out)
  if not moved then
    -- Another build may have won the race; its library is the same bytes.
    local raced, _ = Fs.status(out)
    if raced ~= nil and raced.exists then
      return true, ""
    end
    return false, tostring(move_trouble)
  end
  return true, ""
end

--- Returns the name of every vendored tree under `root` (each `vendor/<name>` with a PIN), in name order.
function Patch.names(root: string): {string}?, string
  local entries, trouble = Fs.list(root .. "/vendor")
  if entries == nil then
    return nil, tostring(trouble)
  end
  local names: mut {string} = {}
  for _, name in ipairs(entries) do
    local pinned, _ = Fs.status(root .. "/vendor/" .. name .. "/PIN")
    if pinned ~= nil and pinned.exists then
      names[#names + 1] = name
    end
  end
  return names, ""
end

--- Runs the command-line entry point with `argv` (the arguments after this script's path).
function Patch.main(argv: {string}): integer
  if argv[1] == "--zig-lib" then
    local root, lib, out = argv[2], argv[3], argv[4]
    if root == nil or lib == nil or out == nil or argv[5] ~= nil then
      log:complain("usage: cosmic --standalone internal/build/patch.tl --zig-lib <root> <lib> <out>")
      return 2
    end
    local written, trouble = Patch.zig_lib(root, lib, out)
    if not written then
      log:complain(trouble)
      return 1
    end
    return 0
  end
  local root, cache = argv[1], argv[2]
  if root == nil or cache == nil or argv[3] ~= nil then
    log:complain("usage: cosmic --standalone internal/build/patch.tl <root> <cache>")
    return 2
  end
  local names, trouble = Patch.names(root)
  if names == nil then
    log:complain(trouble)
    return 1
  end
  local lines: mut {string} = {}
  for _, name in ipairs(names) do
    local dir, prepare_trouble = Patch.prepare(root, name, cache)
    if dir == nil then
      log:complain(prepare_trouble)
      return 1
    end
    lines[#lines + 1] = name .. "\t" .. dir .. "\n"
  end
  local put, put_trouble = Stream.to_fd(1):write(table.concat(lines))
  if not put then
    log:complain(tostring(put_trouble))
    return 1
  end
  return 0
end

return Patch
