local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Zig = require("internal.build.zig")
local paths = require("internal.build.paths")
local tree = require("internal.build.tree")
local rebuild_lock = require("internal.build.rebuild_lock")
local sys = require("cosmic.sys")
local work = require("internal.build.work")
local type _ = require("internal.build.standalone")

Test.policy{ profiles = { "cosmic" }, grants = {
  { path = "internal/build/paths.tl", letters = "r" },
  { path = "build.zig", letters = "r" },
} }

--- `tmp`'s project, made, and the base of build directories beside it,
--- each by its resolved path.
local function project(tmp: string, name?: string): string, string
  local root = tmp .. "/" .. (name or "project")
  assert(Fs.mkdirs(root))
  local real = assert(sys.realpath(tmp))
  return assert(sys.realpath(root)), real .. "/home"
end

local function test_resolution_makes_nothing(tmp: string)
  local root, home = project(tmp)
  local directory, trouble = paths.directory(root, { COSMIC_BUILD_HOME = home })
  assert(directory == home .. "/" .. Hash.hex_sha256(root), trouble)
  assert(paths.required(root, { COSMIC_BUILD_HOME = home }) == directory)
  assert(not assert(Fs.status(home)).exists, "resolving output created a directory")
end

--- A run that prepares its directory while a pass sets one aside waits for it, so what it returns stays: the pass is
--- a process here that holds the gate, and writes `done` before it lets go.
local function test_a_directory_is_prepared_only_once_no_pass_sets_one_aside(tmp: string)
  local root, home = project(tmp)
  assert(sys.mkdir(home, 0x1c0))
  local done = home .. "/done"
  local gate = assert(paths.gate(home, "exclusive"))
  local letting = "local sys, Fs = require('cosmic.sys'), require('cosmic.fs') local _, _ = Fs.put(Fs.stdout, 'up\\n') " ..
    "local ends = require('cosmic.clock').sleep(200000000) " ..
    "assert(ends and Fs.write('" .. done .. "', '')) " .. "local let_go, _ = sys.flock(0, 'unlock') assert(let_go)"
  -- The lock is of the open file, which the child has for its standard input: its unlock is this process's too.
  local started = Test.cosmic({ "-e", letting }, { stdin = gate, stdout = "stream", timeout_ns = Clock.seconds(30) })
  local pass = assert(Child.start(started.argv, started.options))
  assert(Test.line(Stream.lines(assert(pass.stdout_stream))) == "up")
  local directory = assert(paths.prepare(root, { COSMIC_BUILD_HOME = home }))
  assert(assert(Fs.status(done)).exists, "it was prepared while a pass held the gate")
  assert(assert(Fs.status(directory .. "/used")).exists)
  assert(assert(pass:wait()).ok)
  assert(sys.close(gate))
end

--- With no COSMIC_BUILD_HOME the base is the user's cache:
--- XDG_CACHE_HOME's, else HOME's `.cache`, as the tree's other caches.
local function test_the_default_base_is_the_user_cache(tmp: string)
  local root = project(tmp)
  local key = Hash.hex_sha256(root)
  local real = assert(sys.realpath(tmp))
  assert(paths.directory(root, { XDG_CACHE_HOME = real .. "/xdg", HOME = real .. "/h" }) ==
      real .. "/xdg/cosmic/trees/" .. key)
  assert(paths.directory(root, { HOME = real .. "/h", COSMIC_BUILD_HOME = "" }) ==
      real .. "/h/.cache/cosmic/trees/" .. key)
end

--- A root by a link to it names the root's own directory; two roots
--- under one base -- worktrees of one repository -- name two.
local function test_a_link_names_its_root_and_worktrees_keep_apart(tmp: string)
  local root, home = project(tmp)
  local other = project(tmp, "worktree")
  assert(sys.symlink(root, tmp .. "/alias"))
  local env = { COSMIC_BUILD_HOME = home }
  local own = paths.required(root, env)
  assert(paths.required(tmp .. "/alias", env) == own)
  assert(paths.required(tmp .. "/alias/.", env) == own)
  assert(paths.required(other, env) ~= own)
  local real_home = home .. "-real"
  assert(Fs.mkdirs(real_home))
  assert(sys.symlink(real_home, tmp .. "/home-link"))
  assert(paths.required(root, { COSMIC_BUILD_HOME = tmp .. "/home-link" }) ==
      real_home .. "/" .. Hash.hex_sha256(root))
end

--- A COSMIC_BUILD_HOME that is no absolute path, one that would put the
--- build directory inside the project, a root that is no directory and
--- a base no one but this user may write are refused, each naming what
--- is wrong; nothing falls back to the project's `o/`.
local function test_an_unusable_location_is_refused(tmp: string)
  local root, home = project(tmp)
  local directory, trouble = paths.directory(root, { COSMIC_BUILD_HOME = "relative/home" })
  assert(directory == nil and trouble == "COSMIC_BUILD_HOME=relative/home is not an absolute path",
    trouble)
  directory, trouble = paths.directory(root, { COSMIC_BUILD_HOME = root .. "/builds" })
  assert(directory == nil and trouble:find("is inside the project root " .. root, 1, true) ~= nil,
    trouble)
  directory, trouble = paths.directory(tmp .. "/missing", { COSMIC_BUILD_HOME = home })
  assert(directory == nil and trouble:find(tmp .. "/missing", 1, true) ~= nil, trouble)
  assert(Fs.write(tmp .. "/file", ""))
  directory, trouble = paths.directory(tmp .. "/file", { COSMIC_BUILD_HOME = home })
  assert(directory == nil and trouble:find("not a directory", 1, true) ~= nil, trouble)
  directory, trouble = paths.directory(root, { HOME = "", XDG_CACHE_HOME = "" })
  assert(directory == nil and trouble:find("set COSMIC_BUILD_HOME", 1, true) ~= nil, trouble)
  assert(sys.mkdir(home, 0x1ff))
  assert(sys.chmod(home, 0x1ff))
  directory, trouble = paths.directory(root, { COSMIC_BUILD_HOME = home })
  assert(directory == nil and trouble == "COSMIC_BUILD_HOME " .. home ..
      ": writable by its group or others", trouble)
  local made, made_trouble = paths.prepare(root, { COSMIC_BUILD_HOME = home })
  assert(made == nil and made_trouble == trouble, made_trouble)
  assert(not assert(Fs.status(root .. "/o")).exists)
end

--- `prepare` makes the base and the directory, each this user's alone.
local function test_prepare_makes_a_private_directory(tmp: string)
  local root, home = project(tmp)
  local env = { COSMIC_BUILD_HOME = home .. "/nested" }
  local made = assert(paths.prepare(root, env))
  assert(made == paths.required(root, env))
  for _, path in ipairs({ home .. "/nested", made }) do
    local st = assert(sys.stat(path))
    assert(st.kind == "dir" and (st.mode & 0x1ff) == 0x1c0, path)
  end
  assert(paths.prepare(root, env) == made)
  assert(not assert(Fs.status(root .. "/o")).exists)
end

--- `prepare` records the directory's use in `used`, each time it is
--- asked, and a lookup does not.
local function test_prepare_records_the_use(tmp: string)
  local root, home = project(tmp)
  local env = { COSMIC_BUILD_HOME = home }
  local directory = assert(paths.required(root, env))
  local used = paths.under(directory).used
  assert(used == directory .. "/used")
  assert(not assert(Fs.status(used)).exists, "a lookup recorded a use")
  assert(paths.prepare(root, env) == directory)
  local now = Clock.now_ns() // 1000000000
  assert(math.abs(assert(sys.stat(used)).mtime - now) < 60, "no use was recorded")
  assert(sys.utimensat(used, nil, nil, now - 7200, 0))
  assert(paths.prepare(root, env) == directory)
  assert(assert(sys.stat(used)).mtime > now - 600, "a use was not recorded again")
  local canonical = assert(sys.realpath(root))
  assert(assert(Fs.read(used)) == paths.record(canonical), assert(Fs.read(used)))
  local view = paths.view()
  assert(view == "" or view:match("^%x[%x-]* mnt:%[%d+%]$") ~= nil, view)
  assert(Fs.basename(directory) == Hash.hex_sha256(canonical))
end

--- A lookup above the base -- an ancestor of COSMIC_BUILD_HOME, whose
--- build directory would be inside it -- or with no cache directory to
--- put one in finds no build directory and no trouble, as for a project
--- never built.
local function test_optional_finds_none_above_the_base(tmp: string)
  local root, home = project(tmp)
  local real = assert(sys.realpath(tmp))
  local env = { COSMIC_BUILD_HOME = home }
  local directory, trouble = paths.optional(real, env)
  assert(directory == nil and trouble == "", trouble)
  directory, trouble = paths.optional(root, { HOME = "", XDG_CACHE_HOME = "" })
  assert(directory == nil and trouble == "", trouble)
  assert(paths.optional(root, env) == paths.required(root, env))
  directory, trouble = paths.optional(root, { COSMIC_BUILD_HOME = "relative" })
  assert(directory == nil and trouble ~= "", "a bad base is no build never made")
end

local function test_bootstrap_and_runtime_resolve_the_same_directory(tmp: string)
  local script = tmp .. "/paths.tl"
  assert(Fs.write(script, (assert(Fs.read("internal/build/paths.tl")))))
  local root, home = project(tmp)
  for _, words in ipairs({ { root }, { "--prepare", root } } as {{string}}) do -- checked: cast_refused
    local argv = { "--standalone", script }
    for _, word in ipairs(words) do
      argv[#argv + 1] = word
    end
    local started = Test.cosmic(argv, {
      cwd = tmp, env = { COSMIC_BUILD_HOME = home }, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(30),
    })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.ok, tostring(result.stderr))
    assert(result.stdout == paths.required(root, { COSMIC_BUILD_HOME = home }) .. "\n",
      tostring(result.stdout))
    assert(assert(Fs.status(home)).exists == (words[1] == "--prepare"), "only --prepare makes the directory")
  end
  local started = Test.cosmic({ "--standalone", script, root }, {
    cwd = tmp, env = { COSMIC_BUILD_HOME = "relative" }, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30),
  })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 1 and result.stdout == "", tostring(result.stdout))
  assert(result.stderr == "internal/build/paths.tl: COSMIC_BUILD_HOME=relative is not an absolute path\n",
    tostring(result.stderr))
end

local function test_bootstrap_refuses_missing_and_extra_roots(tmp: string)
  local script = tmp .. "/paths.tl"
  assert(Fs.write(script, (assert(Fs.read("internal/build/paths.tl")))))
  for _, words in ipairs({ {}, { tmp, tmp }, { "--prepare" }, { "--prepare", tmp, tmp } } as {{string}}) do -- checked: cast_refused, literal_needs_type
    local argv = { "--standalone", script }
    for _, word in ipairs(words) do
      argv[#argv + 1] = word
    end
    local started = Test.cosmic(argv, {
      env = {}, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
    })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.code == 2, tostring(result.stderr))
    assert(result.stdout == "", tostring(result.stdout))
    assert(tostring(result.stderr):find("usage:", 1, true) ~= nil, tostring(result.stderr))
  end
end

local function test_an_empty_project_root_is_refused()
  local directory, trouble = paths.directory("", {})
  assert(directory == nil and trouble == "project root is empty", trouble)
  local ok, raised = pcall(paths.required, "", {})
  assert(not ok and raised == trouble, tostring(raised))
end

--- Every path a build keeps is named under the one directory the
--- resolver names, each apart from the others.
local function test_the_layout_names_each_path_under_the_directory(tmp: string)
  local root, home = project(tmp)
  local layout = paths.resolve(root, { COSMIC_BUILD_HOME = home })
  assert(layout.directory == paths.required(root, { COSMIC_BUILD_HOME = home }))
  local seen: mut {string: string} = {}
  for field, path in pairs(layout as {string: string}) do -- checked: cast_refused
    if field ~= "directory" then
      assert(path:sub(1, #layout.directory + 1) == layout.directory .. "/",
        field .. " is outside the build directory: " .. path)
      assert(seen[path] == nil, field .. " and " .. tostring(seen[path]) .. " name " .. path)
      seen[path] = field
    end
  end
  assert(layout.projection == layout.directory .. "/cosmic.db")
  assert(layout.working == layout.directory .. "/build.db")
  assert(layout.tool == layout.bin .. "/cosmic")
  assert(layout.lock == layout.directory .. "/rebuild.lock")
  assert(paths.core(layout, "x86_64-linux") == layout.cores .. "/x86_64-linux/cosmic-core")
  local ok, raised = pcall(paths.resolve, "", {})
  assert(not ok and tostring(raised) == "project root is empty", tostring(raised))
end

--- build.zig installs into the directory bin/zig hands it as its prefix,
--- by names it spells itself: the raw cores the boot reads, and the
--- sanitized build directory beneath it.
local function test_build_zig_installs_where_the_layout_names()
  local text = assert(Fs.read("build.zig"))
  local layout = paths.under("")
  local core = paths.core(layout, "{s}"):sub(2)
  assert(text:find('"' .. core .. '"', 1, true) ~= nil,
    "build.zig installs no core at " .. core)
  local sanitized = layout.sanitized:sub(2)
  assert(text:find('.sub_path = "' .. sanitized .. '"', 1, true) ~= nil,
    "build.zig boots the checked core outside " .. sanitized)
end

--- A boot (bin/zig's lock and prefix), the verbs (the working database a
--- build opens, the tool they re-enter) and the rebuild lock name one
--- directory for a tree, and one lock in it.
local function test_boot_verbs_and_lock_resolve_alike(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local layout = paths.resolve(root)
  local handle = assert(work.open(root))
  local opened = handle.dir
  assert(work.close(handle))
  assert(opened == layout.directory, opened .. " against " .. layout.directory)
  do
    assert(assert(Fs.status(layout.working)).exists)
  end
  assert(rebuild_lock.hand({}, root).COSMIC_REBUILD_LOCK_HANDED == layout.lock) -- checked: map_field
  assert(Fs.mkdirs(layout.bin))
  assert(Fs.write(layout.tool, ""))
  assert(tree.own_tool(root, layout.tool) == true)
  local status = Zig.with_lock(layout.directory, {}, function(env: {string:string}): integer
    assert(env["COSMIC_REBUILD_LOCK_HANDED"] == layout.lock, env["COSMIC_REBUILD_LOCK_HANDED"])
    local holder = rebuild_lock.holder(root)
    assert(holder:find("is rebuilding the tool", 1, true) ~= nil, holder)
    return 7
  end)
  assert(status == 7)
  assert(not assert(Fs.status(root .. "/o")).exists, "a build wrote o/ in the project")
end
