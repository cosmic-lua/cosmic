--- A cap meets a grant through another mount of what it holds
--- ([`Sandbox.caps_unreached`]): Landlock holds a rule on a file, and a
--- bind shows one, whatever path names it, so a grant of a bind of a
--- capped directory, of one above it or of one beneath it, or of a
--- directory that holds such a bind, would reach the capped files with
--- letters the cap leaves out, though the merge, which meets paths by
--- name, kept them. A file of many names: cosmic/sandbox_caps_link_test.tl.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")

--- The temporary directory, and namespaces of the child's own, which binds an alias of a capped directory.
Test.policy{
  env = { "TMPDIR" },
  profiles = { "cosmic" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

--- Why `policy` cannot hold its caps, or "": [`Sandbox.caps_unreached`] of it merged.
local function unreached(policy: Sandbox.Policy): string
  local merged = assert(Sandbox.union(policy))
  return Sandbox.caps_unreached(merged) or ""
end

--- In a user and mount namespace of its own, binds `args[1]` (a capped directory) at `args[2]`, `args[3]` (the
--- directory above it) at `args[4]`, the cap again at `args[5]` (deep in a directory) and `args[6]` (beneath the
--- cap) at `args[7]` (`args[8]` a sibling that holds none), then `args[9]` in `args[10]`, and says what
--- [`Sandbox.caps_unreached`] makes of a grant of each: `name=<why>` lines, or `skip=<why>` where the namespace
--- cannot be made. CLONE_NEWUSER 0x10000000, CLONE_NEWNS 0x20000; MS_BIND 4096, MS_REC 16384, MS_PRIVATE 262144.
test_child.register("aliases", function(args: {string}): integer
  local capped, alias, above, alias_above = args[1]!, args[2]!, args[3]!, args[4]!
  local deep, beneath, alias_beneath = args[5]!, args[6]!, args[7]!
  local uid, gid = sys.getuid(), sys.getgid()
  local shared, shared_why = testing.unshare(0x10000000 | 0x20000)
  if not shared then
    print("skip=unshare: " .. tostring(shared_why))
    return 0
  end
  local function wrote(path: string, text: string): boolean
    local fd = sys.open(path, sys.O_WRONLY)
    if fd == nil then return false end
    local n = sys.write(fd, text)
    local closed, _ = sys.close(fd)
    return closed == true and n == #text
  end
  if not (wrote("/proc/self/setgroups", "deny") and wrote("/proc/self/uid_map", string.format("%d %d 1", uid, uid)) and
      wrote("/proc/self/gid_map", string.format("%d %d 1", gid, gid))) then
    print("skip=the namespace's id maps cannot be written")
    return 0
  end
  local private, private_why = testing.mount(nil, "/", nil, 262144 | 16384)
  if not private then
    print("skip=mount /: " .. tostring(private_why))
    return 0
  end
  for _, bind in ipairs({ { capped, alias }, { above, alias_above }, { capped, deep }, { beneath, alias_beneath } }) do
    local mounted, mounted_why = testing.mount(bind[1]!, bind[2]!, nil, 4096)
    if not mounted then
      print("skip=mount " .. bind[2]! .. ": " .. tostring(mounted_why))
      return 0
    end
  end
  local cap: Sandbox.Grant = { at_most = capped, letters = "r" }
  print("alias=" .. unreached({ grants = { { path = above, letters = "r" }, { path = alias, letters = "rw" }, cap } }))
  print("above=" .. unreached({ grants = { { path = alias_above, letters = "rwc" }, cap } }))
  print("deep=" .. unreached({ grants = { { path = above, letters = "r" }, { path = deep:match("^(.*)/[^/]+/[^/]+$")!,
    letters = "rw" }, cap } }))
  print("beneath=" .. unreached({ grants = { { path = above, letters = "r" }, { path = alias_beneath, letters = "rw" },
    cap } }))
  -- Capped at the alias's name too, the alias is held; a writable sibling that holds no alias is not refused.
  print("capped=" .. unreached({ grants = { { path = above, letters = "r" }, { path = alias, letters = "rw" }, cap,
    { at_most = alias, letters = "r" } } }))
  print("sibling=" .. unreached({ grants = { { path = above, letters = "r" }, { path = args[8]!, letters = "rwc" }, cap } }))
  print("plain=" .. unreached({ grants = { { path = above, letters = "r" }, { path = alias, letters = "r" }, cap } }))
  -- `args[9]` holds another name of a capped file, shown beneath `args[10]` by a bind alone.
  local bound, bound_why = testing.mount(args[9]!, args[10]! .. "/bound", nil, 4096)
  if not bound then
    print("skip=mount " .. args[10]! .. "/bound: " .. tostring(bound_why))
    return 0
  end
  -- A bind of a directory that a grant shows beneath the cap from elsewhere.
  print("source=" .. unreached({ grants = { { path = capped, from = args[9]!, letters = "r" },
    { path = args[10]!, letters = "rw" }, cap } }))
  print("linked=" .. unreached({ grants = { { path = above, letters = "r" }, { path = args[10]!, letters = "rw" }, cap } }))
  return 0
end)

local function test_a_grant_of_a_bind_alias_of_a_capped_dir_is_refused(tmp: string)
  local base = assert(sys.realpath(tmp))
  local data = base .. "/data"
  assert(Fs.mkdirs(data .. "/.git"))
  assert(Fs.mkdirs(base .. "/alias"))
  assert(Fs.mkdirs(base .. "/alias_above"))
  assert(Fs.mkdirs(base .. "/mnt/sub/deep"))
  assert(Fs.mkdirs(data .. "/.git/hooks"))
  assert(Fs.mkdirs(base .. "/hooks"))
  assert(Fs.mkdirs(base .. "/other"))
  assert(Fs.mkdirs(base .. "/links"))
  assert(Fs.mkdirs(base .. "/holds/bound"))
  assert(Fs.write(data .. "/.git/config", "kept"))
  assert(sys.link(data .. "/.git/config", base .. "/links/config"))
  local started = Test.cosmic(test_child.words(base, "cosmic.sandbox_caps_file_test", "aliases",
    { data .. "/.git", base .. "/alias", data, base .. "/alias_above", base .. "/mnt/sub/deep", data .. "/.git/hooks",
      base .. "/hooks", base .. "/other", base .. "/links", base .. "/holds" }),
    { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local said = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. said)
  local skip = said:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip) end
  local got: mut {string: string} = {}
  for name, why in said:gmatch("(%w+)=([^\n]*)") do
    got[name] = why
  end
  -- A writable grant of an alias of the capped directory, of an alias of the directory above it, of a directory
  -- that holds an alias deeper down, and of an alias of what the cap holds.
  for _, name in ipairs({ "alias", "above", "deep", "beneath" }) do
    assert((got[name] or ""):find("a mount that shows cap", 1, true) ~= nil, name .. ": " .. said)
  end
  assert((got["linked"] or ""):find("holds/bound/config, another name of", 1, true) ~= nil, said)
  assert((got["source"] or ""):find("holds/bound, which grant", 1, true) ~= nil, said)
  -- An alias granted no more than the cap gives is held, and so is one capped by its own name, and a sibling.
  assert(got["plain"] == "" and got["capped"] == "" and got["sibling"] == "", said)
end

--- In a user and mount namespace of its own, mounts an overlay at `args[4]` of lower directory `args[2]` and upper
--- directory `args[3]`, beneath the cap `args[1]` (work directory `args[5]`), and a bind that a later mount at
--- `args[6]` hides; and beneath `args[7]` read-only overlays whose second lower directory lies beneath the cap, named
--- by `lowerdir+=` (`plus`), with an escaped `:` in its name (`escaped`), through a link (`linked`), by `lowerdir+=`
--- with a `:` in its name (`colon`), with an escaped `,` (`comma`) and through a bind of the cap (`bound`); and a bind
--- of the cap moved beneath a later mount (`moved`). Says what [`Sandbox.caps_unreached`] makes of a writable grant of
--- each (`<name>=<why>`), of a sibling of the cap that holds none (`sibling=<why>`), and of the hidden bind's place
--- (`hidden=<why>`), or `skip=<why>` where the namespace or a mount cannot be made. CLONE_NEWUSER 0x10000000,
--- CLONE_NEWNS 0x20000; MS_BIND 4096, MS_MOVE 8192, MS_REC 16384, MS_PRIVATE 262144, MS_RDONLY 1.
test_child.register("overlay", function(args: {string}): integer
  local capped, lower, upper, point, work, hiding = args[1]!, args[2]!, args[3]!, args[4]!, args[5]!, args[6]!
  local more = args[7]!
  local uid, gid = sys.getuid(), sys.getgid()
  local shared, shared_why = testing.unshare(0x10000000 | 0x20000)
  if not shared then
    print("skip=unshare: " .. tostring(shared_why))
    return 0
  end
  local function wrote(path: string, text: string): boolean
    local fd = sys.open(path, sys.O_WRONLY)
    if fd == nil then return false end
    local n = sys.write(fd, text)
    local closed, _ = sys.close(fd)
    return closed == true and n == #text
  end
  if not (wrote("/proc/self/setgroups", "deny") and wrote("/proc/self/uid_map", string.format("%d %d 1", uid, uid)) and
      wrote("/proc/self/gid_map", string.format("%d %d 1", gid, gid))) then
    print("skip=the namespace's id maps cannot be written")
    return 0
  end
  local private, private_why = testing.mount(nil, "/", nil, 262144 | 16384)
  if not private then
    print("skip=mount /: " .. tostring(private_why))
    return 0
  end
  local options = "lowerdir=" .. lower .. ",upperdir=" .. upper .. ",workdir=" .. work
  local mounted, mounted_why = testing.mount("overlay", point, "overlay", 0, options)
  if not mounted then
    print("skip=mount overlay: " .. tostring(mounted_why))
    return 0
  end
  -- A bind of the cap at `hiding`/inner, hidden by a later tmpfs at `hiding`.
  local bound, bound_why = testing.mount(capped, hiding .. "/inner", nil, 4096)
  local covered, covered_why = testing.mount("tmpfs", hiding, "tmpfs", 0)
  if not (bound and covered) then
    print("skip=mount " .. hiding .. ": " .. tostring(bound_why or covered_why))
    return 0
  end
  local function step(source: string?, at: string, kind: string?, flags: integer): boolean
    local done, why = testing.mount(source, at, kind, flags)
    if not done then print("skip=mount " .. at .. ": " .. tostring(why)) end
    return done == true
  end
  local layered: {{string}} = {
    { "plus", "lowerdir+=" .. lower .. ",lowerdir+=" .. capped .. "/plus" },
    { "escaped", "lowerdir=" .. lower .. ":" .. capped .. "/a\\:b" },
    { "linked", "lowerdir=" .. lower .. ":" .. more .. "/link/linked" },
    { "colon", "lowerdir+=" .. lower .. ",lowerdir+=" .. capped .. "/c:d" },
    { "comma", "lowerdir=" .. lower .. ":" .. capped .. "/e\\,f" },
    { "bound", "lowerdir=" .. lower .. ":" .. more .. "/alias/bound" },
  }
  if not step(capped, more .. "/alias", nil, 4096) then return 0 end
  for _, each in ipairs(layered) do
    local done, why = testing.mount("overlay", more .. "/" .. each[1]!, "overlay", 1, each[2]!)
    if not done then
      print("skip=mount " .. each[1]! .. " overlay: " .. tostring(why))
      return 0
    end
  end
  -- A bind of the cap at moving/alias, in a tmpfs then moved beneath a tmpfs mounted after it.
  if not step("tmpfs", more .. "/moving", "tmpfs", 0) then return 0 end
  assert(Fs.mkdirs(more .. "/moving/alias"))
  if not (step(capped, more .. "/moving/alias", nil, 4096) and step("tmpfs", more .. "/moved", "tmpfs", 0)) then
    return 0
  end
  assert(Fs.mkdirs(more .. "/moved/at"))
  if not step(more .. "/moving", more .. "/moved/at", nil, 8192) then return 0 end
  local cap: Sandbox.Grant = { at_most = capped, letters = "r" }
  local above = Fs.dirname(capped)
  for _, name in ipairs({ "plus", "escaped", "linked", "colon", "comma", "bound", "moved" }) do
    print(name .. "=" .. unreached({ grants = { { path = above, letters = "r" },
      { path = more .. "/" .. name, letters = "rw" }, cap } }))
  end
  local function said(name: string, path: string, letters: string)
    local grants: {Sandbox.Grant} = { { path = above, letters = "r" }, { path = path, letters = letters }, cap }
    print(name .. "=" .. unreached({ grants = grants }))
  end
  said("overlay", point, "rw")
  said("sibling", lower, "rw")
  said("hidden", hiding, "rwc")
  local linked, linked_why = testing.mount("overlay", more .. "/upper", "overlay", 0,
    "lowerdir=" .. lower .. ",upperdir=" .. more .. "/links,workdir=" .. more .. "/work")
  if not linked then
    print("skip=mount upper overlay: " .. tostring(linked_why))
    return 0
  end
  said("upper", more .. "/upper", "rw")
  -- The same directory as a lower one is not written.
  local under, under_why = testing.mount("overlay", more .. "/under/at", "overlay", 0,
    "lowerdir=" .. more .. "/links,upperdir=" .. more .. "/fresh,workdir=" .. more .. "/work2")
  if not under then
    print("skip=mount lower overlay: " .. tostring(under_why))
    return 0
  end
  said("under", more .. "/under", "rw")
  return 0
end)

--- An overlay whose upper or lower directory lies beneath a cap shows the capped files at its own point, which the
--- cap does not meet by name: a writable grant of it is refused, however the overlay names the directory. So is one
--- of a bind of the cap moved beneath a mount made after it, which mountinfo lists first. A mount a later one hides
--- shows nothing, so a grant of the place that hides it is not.
local function test_a_grant_of_an_overlay_of_a_capped_dir_is_refused(tmp: string)
  local base = assert(sys.realpath(tmp))
  local capped, more = base .. "/data/.git", base .. "/more"
  for _, dir in ipairs({ capped .. "/upper", base .. "/lower", base .. "/work", base .. "/merged",
      base .. "/hiding/inner", capped .. "/plus", capped .. "/a:b", capped .. "/linked", more .. "/plus",
      more .. "/escaped", more .. "/linked", more .. "/moving", more .. "/moved", capped .. "/c:d", capped .. "/e,f",
      capped .. "/bound", more .. "/colon", more .. "/comma", more .. "/bound", more .. "/alias",
      more .. "/upper", more .. "/links", more .. "/work", more .. "/under/at", more .. "/fresh", more .. "/work2" }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.write(capped .. "/config", "kept"))
  assert(sys.link(capped .. "/config", more .. "/links/config"))
  assert(sys.symlink(capped, more .. "/link"))
  local started = Test.cosmic(test_child.words(base, "cosmic.sandbox_caps_file_test", "overlay",
    { capped, base .. "/lower", capped .. "/upper", base .. "/merged", base .. "/work", base .. "/hiding", more }),
    { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local said = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. said)
  local skip = said:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip) end
  local got: mut {string: string} = {}
  for name, why in said:gmatch("(%w+)=([^\n]*)") do
    got[name] = why
  end
  for _, name in ipairs({ "overlay", "plus", "escaped", "linked", "colon", "comma", "bound", "moved" }) do
    assert((got[name] or ""):find("a mount that shows cap", 1, true) ~= nil, name .. ": " .. said)
  end
  assert(got["sibling"] == "" and got["hidden"] == "" and got["under"] == "", said)
  -- An overlay writes its upper directory's files, another name of a capped file among them.
  assert((got["upper"] or ""):find("more/links/config, another name of", 1, true) ~= nil, said)
end

--- In a user and mount namespace of its own, mounts at `args[3]` a FUSE file system no program serves, whose source
--- names `args[2]` and `args[1]`/branch, beneath the cap `args[1]`, apart at a `:`, and at `args[4]` one of another
--- host's directory of the cap's name. Says what [`Sandbox.caps_unreached`] makes of a writable grant of the
--- directory above it (`joined=<why>`), of `args[2]` (`sibling=<why>`) and of the one above the other host's
--- (`remote=<why>`), or `skip=<why>`. CLONE_NEWUSER 0x10000000, CLONE_NEWNS 0x20000; MS_REC 16384, MS_PRIVATE
--- 262144.
test_child.register("fuse", function(args: {string}): integer
  local capped, other, point = args[1]!, args[2]!, args[3]!
  local uid, gid = sys.getuid(), sys.getgid()
  local shared, shared_why = testing.unshare(0x10000000 | 0x20000)
  if not shared then
    print("skip=unshare: " .. tostring(shared_why))
    return 0
  end
  local function wrote(path: string, text: string): boolean
    local fd = sys.open(path, sys.O_WRONLY)
    if fd == nil then return false end
    local n = sys.write(fd, text)
    local closed, _ = sys.close(fd)
    return closed == true and n == #text
  end
  if not (wrote("/proc/self/setgroups", "deny") and wrote("/proc/self/uid_map", string.format("%d %d 1", uid, uid)) and
      wrote("/proc/self/gid_map", string.format("%d %d 1", gid, gid))) then
    print("skip=the namespace's id maps cannot be written")
    return 0
  end
  local private, private_why = testing.mount(nil, "/", nil, 262144 | 16384)
  local device, device_why = sys.open("/dev/fuse", sys.O_RDWR)
  local second, _ = sys.open("/dev/fuse", sys.O_RDWR)
  if not private or device == nil or second == nil then
    print("skip=" .. tostring(private_why or device_why))
    return 0
  end
  local mounted, mounted_why = testing.mount(other .. ":" .. capped .. "/branch", point, "fuse", 0,
    string.format("fd=%d,rootmode=40000,user_id=%d,group_id=%d", device, uid, gid))
  if not mounted then
    print("skip=mount fuse: " .. tostring(mounted_why))
    return 0
  end
  local remote, remote_why = testing.mount("devbox:" .. capped, args[4]!, "fuse", 0,
    string.format("fd=%d,rootmode=40000,user_id=%d,group_id=%d", second, uid, gid))
  if not remote then
    print("skip=mount remote fuse: " .. tostring(remote_why))
    return 0
  end
  local above: Sandbox.Grant = { path = Fs.dirname(capped), letters = "r" }
  local cap: Sandbox.Grant = { at_most = capped, letters = "r" }
  print("remote=" .. unreached({ grants = { above, { path = Fs.dirname(args[4]!), letters = "rw" }, cap } }))
  print("joined=" .. unreached({ grants = { above, { path = Fs.dirname(point), letters = "rw" }, cap } }))
  print("sibling=" .. unreached({ grants = { above, { path = other, letters = "rw" }, cap } }))
  return 0
end)

--- A sandboxed worker holds no /dev/fuse, so this runs unsandboxed alone (COSMIC_TEST_SANDBOX=0, as root).
local function test_a_grant_of_a_fuse_union_of_a_capped_dir_is_refused(tmp: string)
  local base = assert(sys.realpath(tmp))
  local capped = base .. "/data/.git"
  for _, dir in ipairs({ capped .. "/branch", base .. "/other", base .. "/holds/union", base .. "/far/remote" }) do
    assert(Fs.mkdirs(dir))
  end
  local started = Test.cosmic(test_child.words(base, "cosmic.sandbox_caps_file_test", "fuse",
    { capped, base .. "/other", base .. "/holds/union", base .. "/far/remote" }),
    { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local said = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. said)
  local skip = said:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip) end
  assert(said:find("joined=[^\n]*/holds/union, a mount that shows cap") ~= nil, said)
  assert(said:find("sibling=\n", 1, true) ~= nil and said:find("remote=\n", 1, true) ~= nil, said)
end
