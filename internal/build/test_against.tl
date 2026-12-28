--- `cosmic test --bench --against <old>` times the selected benches on two sides and reports whether the new side is
--- faster, slower or the same. `<old>` names the old side in one of two ways:
---
--- - a checkout of cosmic (a directory with [`bin/cosmic`]) or a commit of the checkout's repository. A commit is
---   written whole into `against/` in the build directory, and `against.commit` records the commit there. A second
---   compare with the same commit writes nothing, and the old tree's tool, kept by its path, rebuilds only what
---   changed. Each side runs in its own checkout with its own tool: the new side in this checkout, the old side in
---   the other. Each test file is checked by its own tree's rules, and each side's `require("cosmic.*")` uses its own
---   tree's standard library. This is how cosmic's own tree compares.
--- - a binary (a path or a name on PATH), for a project. Each binary runs its own copy of the chosen test files in a
---   separate directory, along with the project modules they require and the testdata/ they name. Each side's
---   `require("cosmic.*")` uses its own built-in standard library. In cosmic's own tree a binary is refused, because
---   a copy of a tree test file is checked as a project file, which the tree's markers do not excuse.
---
--- Each round runs one `cosmic test --bench --json` child for each side, alternating which side goes first, and keeps
--- each bench's fastest batch as that round's sample. [`Bench.compare`] pairs the rounds. Each side sizes its own
--- batches. The old side must support `--bench`. A SIGHUP, SIGINT or SIGTERM stops the running child, removes the
--- copied files (for a binary side) and exits this process as the signal would have. A partially written commit
--- checkout is written again by the next compare.
local Bench = require("cosmic.bench")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Git = require("cosmic.git")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local logger = require("internal.build.logger")
local paths = require("internal.build.paths")
local plural = require("lang.plural")
local tree = require("internal.build.tree")
local sys = require("cosmic.sys")
local LibraryNames = require("internal.cosmic.library_names")
local Lexer = require("lang.lexer")
local TestNames = require("lang.test_names")
local log = logger.log

local record test_against
  --- The rounds `--against` runs unless `--rounds` says otherwise.
  DEFAULT_ROUNDS: integer
  --- The fewest rounds that give a band.
  MIN_ROUNDS: integer

  --- What a compare run asks.
  record Ask
    --- The checkout's root.
    root: string
    --- The selectors, relative to `root`: files, directories, or a file and a bench's name (`file:bench_x`).
    selectors: {string}
    --- The old side: a checkout of cosmic, a commit of the root's repository, or a binary (a path or a name on
    --- PATH).
    old: string
    --- The number of rounds, at least six; nil if not set on the command line (defaults to
    --- [`test_against.DEFAULT_ROUNDS`]).
    rounds?: integer
    --- The minimum duration of one child's batch.
    target_ms: integer
    --- One JSON object per bench in place of the table.
    json: boolean
    --- The checkout the tool was built from ([`tree.standing`]'s `carried`). A test sets it so
    --- that its tree is taken for cosmic's own. Defaults to the checkout this binary records.
    built?: string
  end
end

test_against.DEFAULT_ROUNDS = 20
test_against.MIN_ROUNDS = 6

--- The number of batches each child times. The round keeps the fastest batch.
local CHILD_BATCHES <const> = 3

--- Maximum runtime in seconds for a timed child.
local CHILD_SECONDS <const> = 600

--- Maximum runtime in seconds for the first child of a side. An old checkout boots its tool, which builds its C code
--- with zig if no release has it.
local FIRST_SECONDS <const> = 1800

--- What a side runs and where.
local record Side
  label: string
  --- The binary the side runs, as named in the comparison output.
  binary: string
  argv: {string}
  env: {string: string}
  fds: {integer: integer | string}
  root: string
  --- Nanoseconds per operation for each bench, one sample per round, keyed by the name the child prints.
  samples: mut {string: mut {number}}
  --- Each bench's batch size and bytes, from its last child.
  sizes: mut {string: integer}
  bytes: mut {string: integer}
end

--- The files copied to each side, their paths in the copy, and the original path of each copied test file.
local record Copy
  --- Maps each source path (relative to the root) to its path in the copy.
  files: mut {string: string}
  --- The order the files were found in.
  order: mut {string}
  --- Maps each chosen test file's path in the copy back to its path in the checkout.
  back: mut {string: string}
  --- The child's selectors, in the copy's paths.
  selectors: mut {string}
end

--- Returns true if the test file `text` defines a bench: a `local function bench_*` at the start of a line, outside
--- any string.
local function has_bench(text: string): boolean
  if text:find("local function bench_", 1, true) == nil then return false end
  local tokens = Lexer.lex(text, "").tokens
  for i = 1, Lexer.count(tokens) - 2 do
    if Lexer.text(tokens, i) == "local" and Lexer.x(tokens, i) == 1 and Lexer.text(tokens, i + 1) == "function" and
        TestNames.is_bench(Lexer.text(tokens, i + 2)) then
      return true
    end
  end
  return false
end

--- Returns where `path` goes in the copy. Files under cosmic/ go to stdlib/ because cosmic/ is cosmic's own.
local function placed(path: string): string
  if path:sub(1, 7) == "cosmic/" then return "stdlib/" .. path:sub(8) end
  return path
end

local function skip_dir(_: string, name: string, kind: Fs.Kind): boolean
  return kind == "dir" and (name:sub(1, 1) == "." or name == "o" or name == "testdata")
end

--- Returns the test files with a bench under `dir` (relative to `root`, or "." for the root).
local function bench_files(root: string, dir: string): {string}
  local base = if dir == "." then root else root .. "/" .. dir end
  local found = assert(Fs.walk(base, { skip = skip_dir }))
  local out: mut {string} = {}
  for _, rel in ipairs(found) do
    if rel:sub(-8) == "_test.tl" then
      local text, _ = Fs.read(base .. "/" .. rel)
      if text ~= nil and has_bench(text) then
        out[#out + 1] = if dir == "." then rel else dir .. "/" .. rel end
      end
    end
  end
  return out
end

--- Adds `path`, the tree modules it requires, and the testdata/ paths it references to `copy`, once each.
local function add(root: string, copy: Copy, path: string)
  if copy.files[path] ~= nil then return end
  copy.files[path] = placed(path)
  copy.order[#copy.order + 1] = path
  if path:sub(1, 9) == "testdata/" then return end
  local text = assert(Fs.read(root .. "/" .. path))
  for name in text:gmatch('require%("([%w_%.]+)"%)') do
    if not LibraryNames.has(name) then
      local module = name:gsub("%.", "/") .. ".tl"
      local there, _ = Fs.status(root .. "/" .. module)
      if there ~= nil and there.exists and not there.is_dir then add(root, copy, module) end
    end
  end
  for dir in text:gmatch('"(testdata/[%w_%-%.]+)') do
    local there, _ = Fs.status(root .. "/" .. dir)
    if there ~= nil and there.exists then add(root, copy, dir) end
  end
end

--- Returns the files and selectors chosen by `ask`, or nil and an error message if selection fails.
local function chosen(ask: test_against.Ask): Copy?, string
  local copy: Copy = { files = {}, order = {}, back = {}, selectors = {} }
  local selectors = if #ask.selectors == 0 then { "." } else ask.selectors end
  for _, selector in ipairs(selectors) do
    local path, name = selector:match("^(.+):(bench_[%w_]*)$")
    path = path or selector
    local there, _ = Fs.status(ask.root .. "/" .. path)
    if there == nil or not there.exists then
      return nil, "--against takes test files and directories of the tree, and " .. selector .. " is neither; name a bench with its file, as x_test.tl:bench_x"
    end
    local files = if there.is_dir then bench_files(ask.root, path) else { path } end
    for _, file in ipairs(files) do
      add(ask.root, copy, file)
      copy.back[placed(file)] = file
      local selected = placed(file) .. (if name ~= nil then ":" .. name else "" end)
      copy.selectors[#copy.selectors + 1] = selected
    end
  end
  if #copy.selectors == 0 then
    return nil, "--against: no bench in " .. table.concat(selectors, ", ")
  end
  return copy, ""
end

--- Returns the absolute path to the binary at `path` or found on PATH, or nil and an error message if it is missing
--- or not a file.
local function resolved(path: string): string?, string
  if path:find("/", 1, true) == nil then
    local found, why = Proc.find(path)
    if found == nil then return nil, path .. " is not on PATH: " .. tostring(why) end
    path = found
  end
  local whole, why = Fs.absolute(path)
  if whole == nil then return nil, path .. ": " .. tostring(why) end
  local there, _ = Fs.status(whole)
  if there == nil or not there.exists or there.is_dir then return nil, whole .. " is not a file" end
  return whole, ""
end

local function side(label: string, binary: string, argv: {string}, env: {string: string},
                    fds: {integer: integer | string}, tmp: string, root: string, copy: Copy): Side
  local into = tmp .. "/" .. label
  for _, from in ipairs(copy.order) do
    local to = into .. "/" .. assert(copy.files[from])
    assert(Fs.mkdirs(Fs.dirname(to)))
    local there = assert(Fs.status(root .. "/" .. from))
    if there.is_dir then
      assert(Fs.copy_tree(root .. "/" .. from, to))
    else
      assert(Fs.write(to, assert(Fs.read(root .. "/" .. from))))
    end
  end
  local whole: mut {string: string} = Env.all()
  for name, value in pairs(env) do
    whole[name] = value
  end
  -- Each side builds its copy into a directory of its own under `tmp`, so removing `tmp` removes the builds.
  whole["COSMIC_BUILD_HOME"] = tmp .. "/" .. label .. "-build"
  return { label = label, binary = binary, argv = argv, env = whole, fds = fds, root = into, samples = {},
    sizes = {}, bytes = {} }
end

--- Runs `s`'s `cosmic test --bench --json` with `words` after it for at most `seconds`. Returns its stdout, or raises
--- with its output on failure. A signal caught by `guard` ends the child and raises. Raises if `guard` caught a
--- signal, stopping the comparison and removing its copies.
local function stop_on_signal(guard: Signal.Guard)
  local signal = guard:cancelled()
  if signal ~= 0 then error("test: --against: stopped by signal " .. tostring(signal), 0) end
end

local function child(s: Side, words: {string}, seconds: integer, guard: Signal.Guard): string
  local argv: mut {string} = {}
  for _, word in ipairs(s.argv) do
    argv[#argv + 1] = word
  end
  for _, word in ipairs({ "test", "--bench", "--json" }) do
    argv[#argv + 1] = word
  end
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local result, why = Child.run(argv, { cwd = s.root, env = s.env, fds = s.fds, stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(seconds) })
  if result == nil then
    stop_on_signal(guard)
    error("test: --against: cannot start the " .. s.label .. " cosmic " .. s.binary .. ": " .. tostring(why), 0)
  end
  if not result.ok then
    local how = if result.timed_out then "ran past " .. tostring(seconds) .. " s"
      elseif result.code ~= nil then "exited " .. tostring(result.code)
      else "was ended by signal " .. tostring(result.signal) end
    local hint = if s.label == "old" then "a bench may use what that binary lacks, or it may not know --bench"
      else "a selector may name what this checkout lacks, or a bench may fail" end
    error(string.format("test: --against: the %s cosmic %s %s in %s; %s:\n%s%s", s.label, s.binary, how, s.root,
      hint, result.stdout or "", result.stderr or ""), 0)
  end
  return result.stdout or ""
end

--- Adds each bench's fastest batch of one child's output to `s`'s samples.
local function take(s: Side, output: string)
  for text in output:gmatch("[^\n]+") do
    if text:sub(1, 1) == "{" then
      local row, _ = Json.decode_object(text)
      if row ~= nil then
        local name, best = Json.string_of(row["name"]), Json.number_of(row["best"])
        if name ~= nil and best ~= nil then
          local list = s.samples[name] or {}
          list[#list + 1] = best
          s.samples[name] = list
          s.sizes[name] = Json.integer_of(row["n"]) or 1
          s.bytes[name] = Json.integer_of(row["bytes"]) or 0
        end
      end
    end
  end
end

--- Returns a bench's name in the checkout from its name in `copy`.
local function shown(copy: Copy, name: string): string
  local path, bench = name:match("^(.+):([%w_]+)$")
  if path == nil or bench == nil then return name end
  return (copy.back[path] or path) .. ":" .. bench
end

--- Prints a comparison of each bench timed by `new` against `old`, using the same number of rounds from each side (at
--- least `rounds`, shown in the header). Prints one line per bench, or a JSON object with `--json`. Raises if `old`
--- lacks rounds for a bench.
local function report(ask: test_against.Ask, copy: Copy, old: Side, new: Side, rounds: integer)
  local names: mut {string} = {}
  for name in pairs(new.samples) do
    names[#names + 1] = name
  end
  table.sort(names)
  local width = 32
  for _, name in ipairs(names) do
    width = math.max(width, #shown(copy, name))
  end
  if not ask.json then local _, _ = logger.out(Bench.compared_header(rounds, width) .. "\n") end
  for _, name in ipairs(names) do
    local old_samples, new_samples = old.samples[name], new.samples[name]
    local want = #assert(new_samples)
    if old_samples == nil or #old_samples ~= want or want < rounds then
      error("test: --against: the old cosmic " .. old.binary .. " timed " .. name .. " in " ..
          tostring(if old_samples == nil then 0 else #old_samples end) .. " of " .. plural.count(want, "round"), 0)
    end
    local label = shown(copy, name)
    local compared = Bench.compare(
      Bench.timing(label, old.sizes[name] or 1, old_samples, old.bytes[name]),
      Bench.timing(label, new.sizes[name] or 1, assert(new_samples), new.bytes[name]))
    local _, _ = logger.out((if ask.json then Bench.compared_record(compared, old.binary, new.binary)
      else Bench.compared_line(compared, width) end) .. "\n")
  end
end

--- Returns the names of the benches that a child's `output` reports as timed.
local function timed_in(output: string): {string: boolean}
  local names: mut {string: boolean} = {}
  for text in output:gmatch("[^\n]+") do
    local row = if text:sub(1, 1) == "{" then Json.decode_object(text) else nil end
    local name = if row ~= nil then Json.string_of(row["name"]) else nil end
    if name ~= nil then names[name] = true end
  end
  return names
end

--- Raises if any side in `sides` timed no bench (for example, if each lacks what its test file requires) or missed a
--- bench that another side timed. Also raises if a side missed a bench, or timed no bench from a file with benches,
--- that `ask` selects by name. `timed` holds the benches timed by each side.
local function refuse_untimed(ask: test_against.Ask, copy: Copy, sides: {Side}, timed: {{string: boolean}})
  for i, s in ipairs(sides) do
    local here = assert(timed[i])
    if next(here) == nil then
      local what = if #copy.selectors == 0 then "" else " of " .. table.concat(copy.selectors, ", ") end
      -- A binary's side is a copy, gone by the time this is read.
      local where = if #copy.order == 0 then " in " .. s.root else " with that cosmic" end
      error("test: --against: the " .. s.label .. " cosmic " .. s.binary .. " timed no bench" .. what ..
          "; `cosmic test --bench`" .. where .. " says why", 0)
    end
    local missing: mut {string} = {}
    for _, there in ipairs(timed) do
      for name in pairs(there) do
        if here[name] == nil then missing[#missing + 1] = shown(copy, name) end
      end
    end
    for _, selector in ipairs(ask.selectors) do
      local found = selector:find("%.tl:bench_[%w_]*$") == nil
      if found and selector:find("%.tl$") ~= nil then
        -- A file with no bench (which a file pattern may match) does not count as a missed bench.
        local text, _ = Fs.read(ask.root .. "/" .. selector)
        found = text == nil or not has_bench(text)
      end
      for _, name in ipairs(missing) do
        found = found or name == selector
      end
      for name in pairs(here) do
        local whole = shown(copy, name)
        found = found or whole == selector or whole:sub(1, #selector + 1) == selector .. ":"
      end
      if not found then missing[#missing + 1] = selector end
    end
    table.sort(missing)
    if #missing > 0 then
      error("test: --against: the " .. s.label .. " cosmic " .. s.binary .. " did not time " ..
          table.concat(missing, ", ") .. "; name benches that both sides have and this host can run, as x_test.tl:bench_x", 0)
    end
  end
end

--- Runs one untimed child for each side in `sides`, then runs `rounds` timed rounds alternating which side goes
--- first. Records each bench's fastest batch from each child as that side's sample for the round.
local function run_rounds(ask: test_against.Ask, copy: Copy, sides: {Side}, rounds: integer, guard: Signal.Guard)
  local words: mut {string} = { "--rounds", tostring(CHILD_BATCHES), "--target-ms", tostring(ask.target_ms) }
  for _, selector in ipairs(copy.selectors) do
    words[#words + 1] = selector
  end
  -- One untimed child per side builds its copy and warms the page cache. This lets a binary that cannot run, or a
  -- bench one side cannot time, fail first.
  local timed: mut {{string: boolean}} = {}
  for i, s in ipairs(sides) do
    stop_on_signal(guard)
    timed[i] = timed_in(child(s, words, FIRST_SECONDS, guard))
  end
  refuse_untimed(ask, copy, sides, timed)
  local tty = Proc.tty(2)
  for round = 1, rounds do
    if tty then
      local _, _ = Fs.stderr:write(string.format("\rtest: --against: round %d/%d", round, rounds))
    end
    local order: mut {Side} = {}
    for i = 1, #sides do
      order[i] = assert(sides[if round % 2 == 1 then i else #sides + 1 - i end])
    end
    for _, s in ipairs(order) do
      stop_on_signal(guard)
      take(s, child(s, words, CHILD_SECONDS, guard))
    end
  end
  if tty then local _, _ = Fs.stderr:write("\r\27[K") end
end

local function compare(ask: test_against.Ask, copy: Copy, old: Side, new: Side, guard: Signal.Guard)
  local rounds = ask.rounds or test_against.DEFAULT_ROUNDS
  run_rounds(ask, copy, { new, old }, rounds, guard)
  report(ask, copy, old, new, rounds)
end

--- Returns a side that runs `argv` in the checkout `root` as it is, with this process's environment overridden by
--- `env`. Each checkout has its own build directory ([`internal.build.paths`] names it by the checkout's path), so a
--- set COSMIC_BUILD_HOME holds both.
local function in_place(label: string, binary: string, argv: {string}, env: {string: string},
                        fds: {integer: integer | string}, root: string): Side
  local whole: mut {string: string} = Env.all()
  for name, value in pairs(env) do
    whole[name] = value
  end
  return { label = label, binary = binary, argv = argv, env = whole, fds = fds, root = root, samples = {},
    sizes = {}, bytes = {} }
end

--- The resolved old side: a binary, an existing cosmic checkout to run in place, or a commit to write into a
--- checkout.
local record Old
  --- The binary's absolute path, for a binary.
  binary?: string
  --- The checkout's absolute path, for a checkout named as a directory.
  checkout?: string
  --- The commit, for a commit, "" otherwise.
  commit: string
  --- The commit's files by path, for a commit.
  files?: {string: Git.TreeEntry}
  --- Reason the argument does not name an old side, or "" if it is valid.
  why: string
  --- Exit code to return if the argument does not name an old side.
  code: integer
end

local function is_file(path: string): boolean
  local there, _ = Fs.status(path)
  return there ~= nil and there.exists and not there.is_dir
end

local LINK <const> = "120000"
local SUBMODULE <const> = "160000"

--- Returns why `files` cannot be written under a directory, or "" if all paths are safe. Rejects paths that are
--- empty, absolute, contain an empty, `.`, `..`, or `.git` segment, or pass under a symlink of the commit, because
--- they would write outside the directory or through a link.
local function files_trouble(files: {string: Git.TreeEntry}): string
  for path in pairs(files) do
    if path == "" or path:sub(1, 1) == "/" or path:sub(-1) == "/" or path:find("//", 1, true) ~= nil or
        path:find("%z") ~= nil then
      return "the path " .. string.format("%q", path) .. " holds an empty part"
    end
    local prefix = ""
    for part in path:gmatch("[^/]+") do
      local folded = part:lower():gsub("[%. ]+$", "")
      if part == "." or part == ".." or folded == ".git" or folded == "git~1" then
        return "the path " .. string.format("%q", path) .. " holds a \"" .. part .. "\" part"
      end
      if prefix ~= "" then
        local above = files[prefix]
        if above ~= nil then
          return "the path " .. string.format("%q", path) .. " stands under " .. prefix .. ", which is not a directory"
        end
        prefix = prefix .. "/" .. part
      else
        prefix = part
      end
    end
  end
  return ""
end

--- Returns the commit named by `spec` in the repository at `root` and its files. Returns nil, an empty table, and an
--- error message if `spec` does not name a commit of a cosmic checkout.
local function commit_of(root: string, spec: string): string?, {string: Git.TreeEntry}, string
  local repo, open_trouble = Git.open(root)
  if repo == nil then
    return nil, {}, root .. " is not in a git repository (" .. tostring(open_trouble) .. ")"
  end
  local oid, trouble = repo:rev(spec)
  if oid == nil then
    return nil, {}, "it does not name a commit there (" .. tostring(trouble) .. ")"
  end
  local files, files_why = repo:files(oid)
  if files == nil then return nil, {}, "its files: " .. tostring(files_why) end
  local cosmic = files["bin/cosmic"]
  if cosmic == nil or cosmic.mode ~= "100755" then
    return nil, {}, "its commit " .. oid .. " is not a checkout of cosmic: it has no bin/cosmic to run"
  end
  local bad = files_trouble(files)
  if bad ~= "" then return nil, {}, "its commit " .. oid .. " cannot be written out: " .. bad end
  return oid, files, ""
end

--- Writes `files` from commit `oid` of `root`'s repository into `into`, recreating `into` unless `stamp` (written
--- last) already names `oid`. If `stamp` already matches, rewrites `stamp` to update its timestamp. Writes links last
--- so no file is written through a link. Raises on failure or if `guard` caught a signal.
local function write_commit(root: string, oid: string, files: {string: Git.TreeEntry}, into: string, stamp: string,
                            guard: Signal.Guard)
  local kept, _ = Fs.read(stamp)
  if kept == oid .. "\n" and is_file(into .. "/bin/cosmic") then
    -- Rewrite the stamp to update its timestamp: a cache pass removes checkouts unused by any comparison for thirty
    -- days ([`internal.build.cache_lifetime`]).
    local _, _ = Fs.write(stamp, oid .. "\n")
    return
  end
  local repo = assert(Git.open(root))
  local _, _ = Fs.remove(stamp)
  local there, _ = Fs.status(into)
  if there ~= nil and there.exists then
    local removed, left = Fs.remove_tree(into)
    if not removed then
      error("test: --against: cannot remove " .. into .. ": " .. tostring(left), 0)
    end
  end
  log:say("test: --against: writing " .. oid .. " into " .. into)
  local plain: mut {string} = {}
  local links: mut {string} = {}
  for path, entry in pairs(files) do
    -- A submodule's commit is not a file in this repository, so skip it.
    if entry.mode == LINK then
      links[#links + 1] = path
    elseif entry.mode ~= SUBMODULE then
      plain[#plain + 1] = path
    end
  end
  table.sort(plain)
  table.sort(links)
  for _, list in ipairs({ plain, links }) do
    for n, path in ipairs(list) do
      if n % 256 == 0 then stop_on_signal(guard) end
      local entry = assert(files[path])
      local to = into .. "/" .. path
      local made, made_why = Fs.mkdirs(Fs.dirname(to))
      if not made then error("test: --against: " .. tostring(made_why), 0) end
      local object, read_why = repo:read(entry.oid)
      if object == nil then
        error("test: --against: " .. path .. " of " .. oid .. ": " .. tostring(read_why), 0)
      end
      if entry.mode == LINK then
        local linked, link_why = Fs.symlink(object.data, to)
        if not linked then error("test: --against: " .. to .. ": " .. tostring(link_why), 0) end
      else
        local wrote, write_why = Fs.write(to, object.data, if entry.mode == "100755" then 0x1ed else 0x1a4 end)
        if not wrote then error("test: --against: " .. to .. ": " .. tostring(write_why), 0) end
      end
    end
  end
  stop_on_signal(guard)
  local stamped, stamp_why = Fs.write(stamp, oid .. "\n")
  if not stamped then error("test: --against: " .. stamp .. ": " .. tostring(stamp_why), 0) end
end

--- Resolves `ask.old` to a cosmic checkout (if a directory), a binary (if a file), a cosmic checkout commit in the
--- root repository, or a binary name on PATH. If `ask.old` matches none of these, returns an error message and exit
--- code.
local function old_of(ask: test_against.Ask): Old
  local there, _ = Fs.status(ask.old)
  if there ~= nil and there.exists and there.is_dir then
    local whole, why = Fs.absolute(ask.old)
    if whole == nil then
      return { commit = "", why = "--against " .. ask.old .. ": " .. tostring(why), code = 2 }
    end
    if not is_file(whole .. "/bin/cosmic") then
      return { commit = "", why = "--against " .. whole .. " is a directory but not a checkout of cosmic: " ..
          "it has no bin/cosmic", code = 2 }
    end
    return { checkout = whole, commit = "", why = "", code = 0 }
  end
  local commit_trouble = ""
  if there == nil or not there.exists then
    local oid, files, trouble = commit_of(ask.root, ask.old)
    if oid ~= nil then return { commit = oid, files = files, why = "", code = 0 } end
    commit_trouble = trouble
  end
  local binary, binary_trouble = resolved(ask.old)
  if binary == nil then
    local also = if commit_trouble ~= "" then "; as a commit, " .. commit_trouble else "" end
    return { commit = "", why = "--against " .. binary_trouble .. also, code = 2 }
  end
  local standing, standing_trouble = tree.standing(ask.root, ask.built)
  if standing == nil then
    return { commit = "", why = "--against: " .. standing_trouble, code = 5 }
  end
  if standing.own then
    return { commit = "", why = "--against " .. binary .. " is a binary; in cosmic's own tree, a copied " ..
        "test file is checked as a project file, which tree markers do not excuse. Name a commit " ..
        "(--against main) or a checkout of cosmic so each side runs in its own checkout", code = 2 }
  end
  return { binary = binary, commit = "", why = "", code = 0 }
end

--- Returns the first selector in `selectors` that `old` lacks, or nil if all exist. Each selector names a file or
--- directory (and optionally a bench) that the old checkout or commit must also contain; checking early avoids
--- failing on the first child after a boot that can take minutes.
local function lacking(old: Old, selectors: {string}): string?
  for _, selector in ipairs(selectors) do
    local path = selector:match("^(.+):bench_[%w_]*$") or selector
    path = path:gsub("/+$", "")
    local files, checkout = old.files, old.checkout
    if files ~= nil then
      if path ~= "." and files[path] == nil then
        local inside = false
        for name in pairs(files) do
          if name:sub(1, #path + 1) == path .. "/" then
            inside = true
            break
          end
        end
        if not inside then return selector end
      end
    elseif checkout ~= nil then
      local held, _ = Fs.status(checkout .. "/" .. path)
      if held == nil or not held.exists then return selector end
    end
  end
  return nil
end

--- Acquires the exclusive lock for the commit checkout `dir`/against so two comparisons do not overwrite it
--- concurrently, waiting if another comparison holds it. Returns the lock file descriptor, or raises on failure.
local function lock_against(dir: string): integer
  local path = dir .. "/against.lock"
  local fd, trouble = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then error("test: --against: " .. path .. ": " .. trouble, 0) end
  local now, _ = sys.flock(fd, "exclusive", 0)
  if now then return fd end
  log:say("test: --against: another compare holds " .. path .. "; waiting for it")
  local held, held_trouble = sys.flock(fd, "exclusive", -1)
  if not held then
    local _, _ = sys.close(fd)
    error("test: --against: " .. path .. ": " .. tostring(held_trouble), 0)
  end
  return fd
end

--- Resources a comparison releases when it ends: the temporary copy directory and the commit checkout lock.
local record Held
  mut tmp?: string
  mut lock?: integer
end

--- Runs the comparison requested by `ask` and returns an exit code: 0 if both sides timed every bench, 2 for an
--- invalid command line, or 5 if the comparison could not run.
function test_against.run(ask: test_against.Ask): integer
  if (ask.rounds or test_against.DEFAULT_ROUNDS) < test_against.MIN_ROUNDS then
    log:complain("test: --against needs at least " .. plural.count(test_against.MIN_ROUNDS, "round") .. " for its band")
    return 2
  end
  local old = old_of(ask)
  if old.why ~= "" then
    log:complain("test: " .. old.why)
    return old.code
  end
  local copy: Copy
  local old_binary = old.binary
  if old_binary ~= nil then
    local chose, why = chosen(ask)
    if chose == nil then
      log:complain("test: " .. why)
      return 2
    end
    copy = chose
  else
    local missing = lacking(old, ask.selectors)
    if missing ~= nil then
      log:complain("test: --against: " .. missing .. " is not in the old side, " ..
          (if old.commit ~= "" then old.commit else old.checkout or "" end) ..
          "; name a bench with its file, as x_test.tl:bench_x")
      return 2
    end
    -- Both sides run in their checkouts, and name each bench as the checkout does.
    copy = { files = {}, order = {}, back = {}, selectors = {} }
    for _, selector in ipairs(ask.selectors) do
      copy.selectors[#copy.selectors + 1] = selector
    end
  end
  local launched, launch_trouble = Proc.relaunch()
  if launched == nil then
    log:complain("test: --against: cannot start this cosmic again: " .. tostring(launch_trouble))
    return 5
  end
  -- Use this program's own name, not the core binary that relaunch starts.
  local named, _ = Proc.executable()
  local new_binary = named or assert(launched.argv[1])
  local new_argv, new_env, new_fds = launched.argv, launched.env, launched.fds
  -- Held while the children run. A signal ends the running child (Child.run's wait reads the guard), the copies are
  -- removed, and closing the guard ends this process as the signal would have.
  local guard, guard_trouble = Signal.guard()
  if guard == nil then
    log:complain("test: --against: signal guard: " .. tostring(guard_trouble))
    return 5
  end
  local held: Held = {}
  local ok, err = pcall(function()
    local new, older: Side, Side
    if old_binary ~= nil then
      local made, failure = Fs.mkdtemp("cosmic-against-")
      if made == nil then
        error("test: --against: cannot make a temporary directory: " .. tostring(failure), 0)
      end
      held.tmp = made
      new = side("new", new_binary, new_argv, new_env, new_fds, made, ask.root, copy)
      older = side("old", old_binary, { old_binary }, {}, {}, made, ask.root, copy)
    else
      local checkout = old.checkout
      if checkout == nil then
        local dir, dir_trouble = paths.prepare(ask.root)
        if dir == nil then error("test: --against: " .. dir_trouble, 0) end
        held.lock = lock_against(dir)
        checkout = dir .. "/against"
        write_commit(ask.root, old.commit, assert(old.files), checkout, dir .. "/against.commit", guard)
      end
      new = in_place("new", new_binary, new_argv, new_env, new_fds, ask.root)
      older = in_place("old", checkout .. "/bin/cosmic", { checkout .. "/bin/cosmic" }, {}, {}, checkout)
    end
    compare(ask, copy, older, new, guard)
  end)
  local lock_fd, tmp = held.lock, held.tmp
  if lock_fd ~= nil then local _, _ = sys.close(lock_fd) end
  if tmp ~= nil then
    local removed, left = Fs.remove_tree(tmp)
    if not removed then
      log:complain("test: --against: cannot remove " .. tmp .. ": " .. tostring(left))
    end
  end
  if not ok then
    log:complain(tostring(err))
  end
  -- Delivers any signal caught while running, ending this process now that its copies are removed.
  local _, _ = guard:close()
  if not ok then return 5 end
  return 0
end

return test_against
