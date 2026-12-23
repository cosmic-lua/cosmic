--- `cosmic test --bench --against <old>`: times the benches the selectors choose on two sides and says, of each,
--- whether the new side is faster, slower or the same. `<old>` names the old side in one of three ways:
---
--- - a checkout of cosmic (a directory with [`bin/cosmic`]), or a commit of the checkout's repository, which is
---   written whole into `against/` of the build directory (`against.commit` names the commit there, so a second
---   compare with the same commit writes nothing, and the old tree's tool, kept by its path, rebuilds only what
---   changed). Each side runs in its own checkout with its own tool: the new side in this checkout, the old side
---   in the other. A test file is checked by its own tree's rules there, and each side's `require("cosmic.*")` is
---   its own tree's standard library. This is how cosmic's own tree compares.
--- - a round the results store keeps (`bench-<ns>`, or `bench-<ns>:<arm>`): only this cosmic runs, as that arm
---   ran, and the round's samples are the old side's ([`against_stored`]).
--- - a binary, a path or a name on PATH, for a project. Each binary runs its own copy of the chosen test files,
---   copied out of the checkout into a directory of its own with the project modules they require and the testdata/
---   they name, so each side's `require("cosmic.*")` is its own built-in standard library. In cosmic's own tree a
---   binary is refused: a copy of a tree test file is checked as a project's file, which the tree's markers do not
---   excuse.
---
--- Each round runs one `cosmic test --bench --json` child of each side, the two alternating which goes first, and
--- keeps each bench's fastest batch of the child as the round's sample; [`Bench.compare`] pairs the rounds. Each
--- side sizes its own batches. The old side must know `--bench`. The rounds are kept in the checkout's results
--- store ([`internal.build.results`]): a round of two arms, "old" and "new", each round's sample a row. A SIGHUP, SIGINT or
--- SIGTERM ends the child that runs, removes the copies (of a binary's side) and then ends this process as the
--- signal would have; a commit's checkout written in part is written again by the next compare.
local Bench = require("cosmic.bench")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local logger = require("internal.build.logger")
local paths = require("internal.build.paths")
local plural = require("internal.build.plural")
local results = require("internal.build.results")
local tree = require("internal.build.tree")
local sys = require("cosmic.sys")
local LibraryNames = require("internal.cosmic.library_names")
local Lexer = require("lang.lexer")
local TestNames = require("internal.build.test_names")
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
    --- The rounds, at least six; nil where the command line gave none ([`test_against.DEFAULT_ROUNDS`]).
    rounds?: integer
    --- The least length of one child's batch.
    target_ms: integer
    --- Whether the command line gave `target_ms`, not its default.
    target_given: boolean
    --- One JSON object per bench in place of the table.
    json: boolean
    --- The checkout the tool was built from ([`tree.standing`]'s `carried`), which a test gives to stand in
    --- cosmic's own tree; nil reads this binary's.
    built?: string
  end
end

test_against.DEFAULT_ROUNDS = 20
test_against.MIN_ROUNDS = 6

--- The batches each child times; the round keeps the fastest.
local CHILD_BATCHES <const> = 3

--- How long a timed child may run.
local CHILD_SECONDS <const> = 600

--- How long the first child of a side may run: an old checkout's boots its tool, which builds its C with zig where
--- no release has it.
local FIRST_SECONDS <const> = 1800

--- What a side runs and where.
local record Side
  label: string
  --- The binary the side runs, as its arm names it: the file the results store hashes.
  mut binary: string
  argv: {string}
  env: {string: string}
  fds: {integer: integer | string}
  root: string
  --- Each bench's ns per operation, a sample a round, by the name the child prints.
  samples: mut {string: mut {number}}
  --- Each bench's batch size and bytes, from its last child.
  sizes: mut {string: integer}
  bytes: mut {string: integer}
end

--- What is copied to each side: the files under their paths there, and what each copied test file was.
local record Copy
  --- Source path (relative to the root) to the path in the copy.
  files: mut {string: string}
  --- The order the files were found in.
  order: mut {string}
  --- Path in the copy of each chosen test file to its path in the checkout.
  back: mut {string: string}
  --- The child's selectors, in the copy's paths.
  selectors: mut {string}
end

--- Whether the test file `text` has a bench: a `local function bench_*` that begins a line, and is no line of a string.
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

--- Where a file of the checkout goes in the copy: cosmic/ is cosmic's own, so its files go to stdlib/.
local function placed(path: string): string
  if path:sub(1, 7) == "cosmic/" then return "stdlib/" .. path:sub(8) end
  return path
end

local function skip_dir(_: string, name: string, kind: Fs.Kind): boolean
  return kind == "dir" and (name:sub(1, 1) == "." or name == "o" or name == "testdata")
end

--- The test files with a bench under `dir` (relative to `root`, "." for the root).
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

--- Adds `path` to `copy` and what it requires of the tree and the testdata/ it names, once each.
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

--- What the selectors choose, or nil and why.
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

--- A binary named by a path or found on PATH, as an absolute path.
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
  whole["COSMIC_TEST_BENCH_KEEP"] = "0"
  return { label = label, binary = binary, argv = argv, env = whole, fds = fds, root = into, samples = {},
    sizes = {}, bytes = {} }
end

--- Runs `s`'s `cosmic test --bench --json` with `words` after it, for at most `seconds`, and returns its stdout, or
--- raises with what it said. A signal the guard caught ends the child, and this raises.
--- Raises where `guard` caught a signal: the compare stops, and its copies go.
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

--- Adds every timed batch of each bench of one child's output to `s`'s samples, in the order it timed them.
local function take_all(s: Side, output: string)
  for text in output:gmatch("[^\n]+") do
    if text:sub(1, 1) == "{" then
      local row, _ = Json.decode_object(text)
      local name = if row ~= nil then Json.string_of(row["name"]) else nil end
      local batches = if row ~= nil then Json.array_of(row["samples"]) else nil end
      if row ~= nil and name ~= nil and batches ~= nil then
        local list: mut {number} = {}
        for _, v in ipairs(batches) do
          local ns = Json.number_of(v)
          if ns ~= nil then list[#list + 1] = ns end
        end
        s.samples[name] = list
        s.sizes[name] = Json.integer_of(row["n"]) or 1
        s.bytes[name] = Json.integer_of(row["bytes"]) or 0
      end
    end
  end
end

--- The name of a bench as the checkout has it, from its name in the copy.
local function shown(copy: Copy, name: string): string
  local path, bench = name:match("^(.+):([%w_]+)$")
  if path == nil or bench == nil then return name end
  return (copy.back[path] or path) .. ":" .. bench
end

--- Prints the comparison of each bench `new` timed with `old`'s, over as many rounds on each side, at least
--- `rounds` (which the header says): a line or, with `--json`, an object. Raises where `old` lacks a bench's rounds.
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

--- The names of the benches one child's output says it timed.
local function timed_in(output: string): {string: boolean}
  local names: mut {string: boolean} = {}
  for text in output:gmatch("[^\n]+") do
    local row = if text:sub(1, 1) == "{" then Json.decode_object(text) else nil end
    local name = if row ~= nil then Json.string_of(row["name"]) else nil end
    if name ~= nil then names[name] = true end
  end
  return names
end

--- Raises where a side timed no bench, as where each lacks what its test file requires, or lacks one that another
--- of `sides` timed, or where it timed none of a file with benches, or not a bench, that `ask` selects by name: `timed` holds each side's.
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
        -- A file with no bench, as a pattern of files may give, is no bench left out.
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

--- Runs `rounds` rounds of a child of each of `sides`, alternating which goes first, after one untimed child of
--- each, and keeps each bench's fastest batch of each child (of `timing.best_of`) as that side's sample of the
--- round.
local function run_rounds(ask: test_against.Ask, copy: Copy, sides: {Side}, rounds: integer, timing: results.Timing, guard: Signal.Guard)
  local words: mut {string} = { "--rounds", tostring(timing.best_of), "--target-ms", tostring(timing.target_ms) }
  for _, selector in ipairs(copy.selectors) do
    words[#words + 1] = selector
  end
  -- One untimed child each builds its copy and warms the page cache, so a binary that cannot run fails first, and so
  -- does a bench one side cannot time.
  local timed: mut {{string: boolean}} = {}
  for i, s in ipairs(sides) do
    stop_on_signal(guard)
    timed[i] = timed_in(child(s, words, FIRST_SECONDS, guard))
  end
  refuse_untimed(ask, copy, sides, timed)
  local tty = Proc.is_tty(2)
  for round = 1, rounds do
    if tty then
      local _, _ = Fs.put(Fs.stderr, string.format("\rtest: --against: round %d/%d", round, rounds))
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
  if tty then local _, _ = Fs.put(Fs.stderr, "\r\27[K") end
end

--- How a compare times its samples: a child a round, its fastest batch the sample.
local function compare_timing(ask: test_against.Ask): results.Timing
  return { target_ms = ask.target_ms, best_of = CHILD_BATCHES }
end

local function compare(ask: test_against.Ask, copy: Copy, old: Side, new: Side, guard: Signal.Guard)
  local rounds = ask.rounds or test_against.DEFAULT_ROUNDS
  run_rounds(ask, copy, { new, old }, rounds, compare_timing(ask), guard)
  report(ask, copy, old, new, rounds)
end

--- The samples of side `s`, a row for each round of each bench, named as the checkout names it.
local function samples_of(copy: Copy, s: Side): {results.Sample}
  local names: mut {string} = {}
  for name in pairs(s.samples) do
    names[#names + 1] = name
  end
  table.sort(names)
  local out: mut {results.Sample} = {}
  for _, name in ipairs(names) do
    for rep, ns in ipairs(assert(s.samples[name])) do
      out[#out + 1] = { bench = shown(copy, name), rep = rep, ns_per_op = ns, n = s.sizes[name] or 1,
        bytes = s.bytes[name] or 0 }
    end
  end
  return out
end

--- Keeps a round of the `sides`, by name, in the checkout's results store, or raises why it could not.
local function keep(ask: test_against.Ask, copy: Copy, sides: {string: Side}, timing: results.Timing,
                    started_ns: integer)
  local dir, dir_trouble = paths.prepare(ask.root)
  if dir == nil then error("test: --against: results: " .. dir_trouble, 0) end
  local arms: mut {results.Arm} = {}
  for _, name in ipairs({ "old", "new" }) do
    local kept = sides[name]
    if kept ~= nil then
      arms[#arms + 1] = { name = name, path = kept.binary, samples = samples_of(copy, kept) }
    end
  end
  local id, path = results.keep_in(dir, results.keep_bench, { started_ns = started_ns, timing = timing, arms = arms })
  if id == nil then error("test: --against: " .. path, 0) end
  log:say("test: --against: kept round " .. id .. " in " .. path)
end

--- A side that runs `argv` in the checkout `root` as it is, with this process's environment and `env`. Each
--- checkout has a build directory of its own ([`internal.build.paths`] names it by the checkout's path), so a
--- COSMIC_BUILD_HOME set holds both.
local function in_place(label: string, binary: string, argv: {string}, env: {string: string},
                        fds: {integer: integer | string}, root: string): Side
  local whole: mut {string: string} = Env.all()
  for name, value in pairs(env) do
    whole[name] = value
  end
  whole["COSMIC_TEST_BENCH_KEEP"] = "0"
  return { label = label, binary = binary, argv = argv, env = whole, fds = fds, root = root, samples = {},
    sizes = {}, bytes = {} }
end

--- What the old side is: a binary, a checkout of cosmic to run in its place, or a commit to write into one.
local record Old
  --- The binary's absolute path, for a binary.
  binary?: string
  --- The checkout's absolute path, for a checkout named as a directory.
  checkout?: string
  --- The commit, for a commit, "" otherwise.
  commit: string
  --- The commit's files by path, for a commit.
  files?: {string: Git.TreeEntry}
  --- Why the word names no old side, "" where it names one.
  why: string
  --- The exit code to stop with where it names none.
  code: integer
end

local function is_file(path: string): boolean
  local there, _ = Fs.status(path)
  return there ~= nil and there.exists and not there.is_dir
end

local LINK <const> = "120000"
local SUBMODULE <const> = "160000"

--- Why `files` cannot be written under a directory, or "": a path that is empty, absolute, holds an empty, `.`,
--- `..` or `.git` part, or stands under a link of the commit, would write outside it or through a link.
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
          return "the path " .. string.format("%q", path) .. " stands under " .. prefix .. ", which is no directory"
        end
        prefix = prefix .. "/" .. part
      else
        prefix = part
      end
    end
  end
  return ""
end

--- The commit `spec` names in the repository of `root`, with its files, or nil and why it names no commit of a
--- checkout of cosmic.
local function commit_of(root: string, spec: string): string?, {string: Git.TreeEntry}, string
  local repo, open_trouble = Git.open(root)
  if repo == nil then
    return nil, {}, root .. " is in no git repository (" .. tostring(open_trouble) .. ")"
  end
  local oid, trouble = repo:rev(spec)
  if oid == nil then return nil, {}, "it names no commit there (" .. tostring(trouble) .. ")" end
  local files, files_why = repo:files(oid)
  if files == nil then return nil, {}, "its files: " .. tostring(files_why) end
  local cosmic = files["bin/cosmic"]
  if cosmic == nil or cosmic.mode ~= "100755" then
    return nil, {}, "its commit " .. oid .. " is no checkout of cosmic: it has no bin/cosmic to run"
  end
  local bad = files_trouble(files)
  if bad ~= "" then return nil, {}, "its commit " .. oid .. " cannot be written out: " .. bad end
  return oid, files, ""
end

--- Writes `files`, the files of the commit `oid` of `root`'s repository, into `into`, which it makes again unless
--- `stamp`, written last, already names `oid`; then it writes `stamp` again, which dates the use. Links are
--- written last, so no write goes through one. Raises
--- where it cannot, or where `guard` caught a signal.
local function write_commit(root: string, oid: string, files: {string: Git.TreeEntry}, into: string, stamp: string,
                            guard: Signal.Guard)
  local kept, _ = Fs.read(stamp)
  if kept == oid .. "\n" and is_file(into .. "/bin/cosmic") then
    -- Written again to date this use: a cache pass removes a checkout no compare used for thirty days
    -- ([`internal.build.cache_lifetime`]).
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
    -- A submodule's commit is no file of this repository: the checkout goes without it.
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

--- What `ask.old` names, or why it names nothing and the exit code to stop with: a directory is a checkout of
--- cosmic, a file a binary, and any other word a commit of the root's repository that is a checkout of cosmic,
--- or else a binary's name on PATH.
local function old_of(ask: test_against.Ask): Old
  local there, _ = Fs.status(ask.old)
  if there ~= nil and there.exists and there.is_dir then
    local whole, why = Fs.absolute(ask.old)
    if whole == nil then
      return { commit = "", why = "--against " .. ask.old .. ": " .. tostring(why), code = 2 }
    end
    if not is_file(whole .. "/bin/cosmic") then
      return { commit = "", why = "--against " .. whole .. " is a directory but no checkout of cosmic: " ..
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
    return { commit = "", why = "--against " .. binary .. " is a binary, and in cosmic's own tree a copy of a " ..
        "test file is checked as a project's file, which the tree's markers do not excuse: name a commit " ..
        "(--against main) or a checkout of cosmic, and each side runs in its own checkout", code = 2 }
  end
  return { binary = binary, commit = "", why = "", code = 0 }
end

--- The first of `selectors` the old side lacks, or nil: each names a file or directory of the checkout (and
--- maybe a bench), which the old checkout or commit must hold too, or its first child, maybe after a boot of
--- minutes, would fail.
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

--- The tool the old checkout `checkout` runs, as its arm names it: the one in its build directory, or its
--- [`bin/cosmic`] where there is none yet (a checkout whose bin/cosmic is the tool).
local function checkout_tool(checkout: string, env: {string: string}): string
  local dir, _ = paths.directory(checkout, env)
  if dir ~= nil then
    local tool = paths.under(dir).tool
    if is_file(tool) then return tool end
  end
  return checkout .. "/bin/cosmic"
end

--- Takes the lock of the commit checkout `dir`/against, so that two compares do not write it under each other,
--- waiting for another compare that holds it; returns its descriptor, or raises.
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

--- What a compare holds that it lets go of as it ends: the copies' directory and the commit checkout's lock.
local record Held
  mut tmp?: string
  mut lock?: integer
end

--- A round of the results store to compare with, by its id and maybe an arm: `bench-<ns>` or `bench-<ns>:<arm>`.
local record Stored
  id: string
  arm?: string
end

local function stored_round(word: string): Stored?
  local id, arm = word:match("^(bench%-%d+):([%w_]+)$")
  if id ~= nil then return { id = id, arm = arm } end
  if word:match("^bench%-%d+$") ~= nil then return { id = word } end
  return nil
end

--- The lowercase hex sha256 of the file at `path`, or "".
local function sha_of(path: string): string
  local sha, _ = Hash.hex_file("sha256", path)
  return sha or ""
end

--- How many of a compare's changed files it names.
local CHANGED_SHOWN <const> = 10

local function count_of(map: {string: string}): integer
  local n = 0
  for _ in pairs(map) do
    n = n + 1
  end
  return n
end

--- The paths of `files` (sha256 by path from `root`) whose file is gone or holds other bytes now, sorted.
local function changed_files(root: string, files: {string: string}): {string}
  local changed: mut {string} = {}
  for path, sha in pairs(files) do
    if sha_of(if path:sub(1, 1) == "/" then path else root .. "/" .. path end) ~= sha then
      changed[#changed + 1] = path
    end
  end
  table.sort(changed)
  return changed
end

--- The sha256 of each source file the benches `names` of the round `id` load, as the store at `path` keeps them
--- ([`results.bench_files`]). Raises where it cannot be read.
local function stored_files(path: string, id: string, names: {string}): {string: string}
  local db, open_trouble = results.open(path)
  if db == nil then error("test: --against " .. id .. ": " .. open_trouble, 0) end
  local files, why = results.bench_files(db, id, names)
  local _, _ = db:close()
  if files == nil then error("test: --against " .. id .. ": " .. why, 0) end
  return files
end

--- Compares the benches of the round `id` of the checkout's results store (its arm `arm`, or "this", else "new",
--- where none is named) with this cosmic, which runs as the round timed ([`results.Timing`]): where each sample
--- was a batch of one child, this side runs one child of as many batches; where each was the fastest of a child's
--- batches, this side runs a child a sample. Its batches are at least as long as the round's were. The old binary
--- runs no more, so the band holds no change between the two runs (load, heat, the machine), and where each side
--- is one child it is a band of that child's batches, not of processes. The new side's samples are kept as a round
--- of one arm, "new", timed as the round was. Returns the exit code, or nil where the store has no round `id`.
local function against_stored(ask: test_against.Ask, id: string, named_arm: string?): integer?
  local dir, dir_trouble = paths.directory(ask.root)
  if dir == nil then
    log:complain("test: --against " .. id .. ": " .. dir_trouble)
    return 5
  end
  local path = results.path(dir)
  local there, _ = Fs.status(path)
  if there == nil or not there.exists then return nil end
  local db, open_trouble = results.open(path)
  if db == nil then
    log:complain("test: --against " .. id .. ": " .. open_trouble)
    return 5
  end
  local arms, arms_why = db:rows("SELECT name, binary, path FROM arms WHERE round = ?1 ORDER BY name",
    { { text = id } })
  if arms == nil then
    local _, _ = db:close()
    log:complain("test: --against " .. id .. ": results " .. path .. ": " .. tostring(arms_why))
    return 5
  end
  if #arms == 0 then
    local _, _ = db:close()
    return nil
  end
  if ask.rounds ~= nil then
    local _, _ = db:close()
    log:complain("test: --rounds: against a round of the results store, the round's samples set the rounds")
    return 2
  end
  local timing, timing_why = results.bench_timing(db, id)
  if timing == nil then
    local _, _ = db:close()
    log:complain("test: --against " .. id .. ": " .. timing_why .. "; keep a new round to compare with")
    return 2
  end
  if ask.target_given and ask.target_ms ~= timing.target_ms then
    local _, _ = db:close()
    log:complain("test: --target-ms " .. tostring(ask.target_ms) .. ": the round " .. id .. " timed batches of " ..
        "at least " .. tostring(timing.target_ms) .. " ms, and a compare with it times batches as long; give " ..
        "--target-ms " .. tostring(timing.target_ms) .. " or none")
    return 2
  end
  local paths_of: mut {string: string} = {}
  local shas: mut {string: string} = {}
  local listed: mut {string} = {}
  for _, row in ipairs(arms) do
    paths_of[row:text(1)] = row:text(3)
    shas[row:text(1)] = row:text(2)
    listed[#listed + 1] = row:text(1)
  end
  local arm = named_arm or
    (if paths_of["this"] ~= nil then "this" elseif paths_of["new"] ~= nil then "new" else nil end)
  if arm == nil or paths_of[arm] == nil then
    local _, _ = db:close()
    log:complain("test: --against " .. id .. ": the round has the arms " .. table.concat(listed, ", ") ..
        "; name one: --against " .. id .. ":" .. assert(listed[1]))
    return 2
  end
  local samples, samples_why = results.bench_samples(db, id, arm)
  local _, _ = db:close()
  if samples == nil then
    log:complain("test: --against " .. id .. ": " .. tostring(samples_why))
    return 5
  end
  -- The old side is shown as the round and arm it is, not as a binary that ran.
  local old: Side = { label = "old", binary = id .. ":" .. arm, argv = {}, env = {}, fds = {}, root = ask.root,
    samples = {}, sizes = {}, bytes = {} }
  for _, sample in ipairs(samples) do
    local list = old.samples[sample.bench] or {}
    list[#list + 1] = sample.ns_per_op
    old.samples[sample.bench] = list
    old.sizes[sample.bench] = sample.n
    old.bytes[sample.bench] = sample.bytes
  end
  -- Benches with too few samples for a band, and benches of files the checkout no longer has, are left out.
  local short: mut {string} = {}
  local gone: mut {string} = {}
  local benches: mut {string} = {}
  for name, list in pairs(old.samples) do
    local file = name:match("^(.+):[%w_]+$") or name
    local file_there, _ = Fs.status(ask.root .. "/" .. file)
    if #list < test_against.MIN_ROUNDS then
      short[#short + 1] = name
    elseif file_there == nil or not file_there.exists then
      gone[#gone + 1] = name
    else
      benches[#benches + 1] = name
    end
  end
  local left_out: mut {string: boolean} = {}
  for _, name in ipairs(short) do
    old.samples[name] = nil
    left_out[name] = true
  end
  for _, name in ipairs(gone) do
    old.samples[name] = nil
    left_out[name] = true
  end
  table.sort(short)
  table.sort(gone)
  table.sort(benches)
  if #short > 0 and #ask.selectors == 0 then
    log:say("test: --against " .. id .. ": a band needs " .. plural.count(test_against.MIN_ROUNDS, "sample") .. ", " ..
        "which these benches of the round lack (keep a round of more: `cosmic test --bench --rounds " ..
        tostring(test_against.MIN_ROUNDS) .. "`): " .. table.concat(short, ", "))
  end
  if #gone > 0 and #ask.selectors == 0 then
    log:say("test: --against " .. id .. ": this checkout no longer has the files of these benches of the round: " ..
        table.concat(gone, ", "))
  end
  if #benches == 0 then
    log:complain("test: --against " .. id .. ": its arm " .. arm .. " has no bench this checkout can compare with")
    return 2
  end
  -- The selectors given, or each bench of the round.
  local copy: Copy = { files = {}, order = {}, back = {}, selectors = {} }
  for _, selector in ipairs(if #ask.selectors > 0 then ask.selectors else benches end) do
    copy.selectors[#copy.selectors + 1] = selector
  end
  local rounds = 0
  for _, name in ipairs(benches) do
    rounds = math.max(rounds, #assert(old.samples[name]))
  end
  local launched, launch_trouble = Proc.relaunch()
  if launched == nil then
    log:complain("test: --against: cannot start this cosmic again: " .. tostring(launch_trouble))
    return 5
  end
  local named, _ = Proc.executable()
  local new = in_place("new", named or assert(launched.argv[1]), launched.argv, launched.env, launched.fds,
    ask.root)
  local guard, guard_trouble = Signal.guard()
  if guard == nil then
    log:complain("test: --against: signal guard: " .. tostring(guard_trouble))
    return 5
  end
  local missed = false
  local ok, err = pcall(function()
    local started_ns = Clock.now_ns()
    if timing.best_of == 0 then
      local words: mut {string} = { "--rounds", tostring(rounds), "--target-ms", tostring(timing.target_ms) }
      for _, selector in ipairs(copy.selectors) do
        words[#words + 1] = selector
      end
      stop_on_signal(guard)
      -- One child times every bench: sizing each takes a few batches, then it times one a round.
      local seconds = FIRST_SECONDS + (#benches * (rounds + 8) * timing.target_ms) // 100
      take_all(new, child(new, words, seconds, guard))
    else
      run_rounds(ask, copy, { new }, rounds, timing, guard)
    end
    -- Only the benches both sides timed, each over the samples both have. A bench left out above was said.
    local only_new: mut {string} = {}
    local dropped: mut {string} = {}
    local untimed: mut {string} = {}
    local fewest = rounds
    for name, list in pairs(new.samples) do
      local stored = old.samples[name]
      if stored == nil then
        if left_out[name] == nil then only_new[#only_new + 1] = name end
        dropped[#dropped + 1] = name
      else
        local both = math.min(#list, #stored)
        while #list > both do table.remove(list) end
        while #stored > both do table.remove(stored) end
        if both < test_against.MIN_ROUNDS then
          dropped[#dropped + 1] = name
        else
          fewest = math.min(fewest, both)
        end
      end
    end
    for _, name in ipairs(dropped) do
      new.samples[name] = nil
    end
    local shown_few: mut {string} = {}
    for _, name in ipairs(dropped) do
      if old.samples[name] ~= nil then shown_few[#shown_few + 1] = name end
    end
    if #ask.selectors == 0 then
      for _, name in ipairs(benches) do
        if new.samples[name] == nil and old.samples[name] ~= nil then
          local seen = false
          for _, other in ipairs(shown_few) do
            seen = seen or other == name
          end
          if not seen then untimed[#untimed + 1] = name end
        end
      end
    end
    table.sort(only_new)
    table.sort(shown_few)
    table.sort(untimed)
    if #only_new > 0 then
      log:complain("test: --against " .. id .. ": the round has no samples of: " .. table.concat(only_new, ", "))
    end
    if #shown_few > 0 then
      log:complain("test: --against " .. id .. ": this cosmic timed fewer than " ..
          plural.count(test_against.MIN_ROUNDS, "sample") .. " of: " .. table.concat(shown_few, ", "))
    end
    if #untimed > 0 then
      log:complain("test: --against " .. id .. ": this cosmic did not time: " .. table.concat(untimed, ", "))
    end
    missed = #only_new > 0 or #shown_few > 0 or #untimed > 0
    if next(new.samples) == nil then
      error("test: --against " .. id .. ": this cosmic timed none of the round's benches", 0)
    end
    local old_sha = shas[arm] or ""
    local same = old_sha ~= "" and old_sha == sha_of(new.binary)
    log:say("test: --against: compared with " .. id .. " (arm " .. arm .. ", " .. assert(paths_of[arm]) ..
        ", sha256 " .. old_sha:sub(1, 12) .. (if same then ", the same binary as this" else "" end) ..
        "), which ran no more: the band holds no change between the two runs" ..
        (if timing.best_of == 0 then ", and each side is one child, so it is a band of that child's batches"
          else "" end))
    local compared: mut {string} = {}
    for name in pairs(new.samples) do
      compared[#compared + 1] = name
    end
    local files = stored_files(path, id, compared)
    local changed = changed_files(ask.root, files)
    if next(files) == nil then
      log:say("test: --against " .. id .. ": the round names none of its source files, so what changed since " ..
          "is not known")
    elseif #changed == 0 then
      log:say("test: --against " .. id .. ": none of the " .. plural.count(count_of(files), "source file") ..
          " its benches load changed since" .. (if same then ", and the binary is the same: an A/A of the benches' modules" else "" end))
    else
      local named_changed: mut {string} = {}
      for i = 1, math.min(#changed, CHANGED_SHOWN) do
        named_changed[i] = assert(changed[i])
      end
      log:say("test: --against " .. id .. ": " .. plural.count(#changed, "source file") .. " of the " ..
          tostring(count_of(files)) .. " its benches load changed since: " .. table.concat(named_changed, ", ") ..
          (if #changed > CHANGED_SHOWN then ", and " .. tostring(#changed - CHANGED_SHOWN) .. " more" else "" end))
    end
    report(ask, copy, old, new, fewest)
    keep(ask, copy, { new = new }, timing, started_ns)
  end)
  if not ok then log:complain(tostring(err)) end
  local _, _ = guard:close()
  if not ok then return 5 end
  if missed then return 1 end
  return 0
end

--- Runs the compare `ask` asks for and returns the exit code: 0 when both sides timed every bench, 2 for a
--- command line it refuses, 1 when some bench of a stored round has no sample to compare, 5 when the compare could not run.
function test_against.run(ask: test_against.Ask): integer
  -- A word shaped as a round's id is a round where the results store has one, else a commit or a binary.
  local stored = stored_round(ask.old)
  if stored ~= nil then
    local code = against_stored(ask, stored.id, stored.arm)
    if code ~= nil then return code end
  end
  if (ask.rounds or test_against.DEFAULT_ROUNDS) < test_against.MIN_ROUNDS then
    log:complain("test: --against needs at least " .. plural.count(test_against.MIN_ROUNDS, "round") .. " for its band")
    return 2
  end
  local old = old_of(ask)
  if old.why ~= "" then
    log:complain("test: " .. old.why .. (if stored ~= nil then "; and the results store keeps no round " ..
        stored.id else "" end))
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
  -- Named as this program names itself, not by the core the relaunch starts.
  local named, _ = Proc.executable()
  local new_binary = named or assert(launched.argv[1])
  local new_argv, new_env, new_fds = launched.argv, launched.env, launched.fds
  -- Held while the children run: a signal ends the child that runs (Child.run's wait reads the guard), the copies
  -- go, and closing the guard then ends this process as the signal would have.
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
      local started_ns = Clock.now_ns()
      compare(ask, copy, older, new, guard)
      older.binary = checkout_tool(checkout, older.env)
      keep(ask, copy, { old = older, new = new }, compare_timing(ask), started_ns)
      return
    end
    local started_ns = Clock.now_ns()
    compare(ask, copy, older, new, guard)
    keep(ask, copy, { old = older, new = new }, compare_timing(ask), started_ns)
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
  -- Delivers a signal caught meanwhile, which ends this process now that its copies are gone.
  local _, _ = guard:close()
  if not ok then return 5 end
  return 0
end

return test_against
