--- What a program finds after [`Directory.bind`] and [`Directory.unmount`]: itself, and those that it starts.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.directory_bind_fake")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs the steps in `words`, where `@` is `tmp`, and compares what each prints with the lines of `wanted`.
local function says(tmp: string, words: {string}, wanted: {string}, from?: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_bind_fake"))
  local argv: mut {string} = { program }
  for _, word in ipairs(words) do
    argv[#argv + 1] = (word:gsub("@", (tmp:gsub("%%", "%%%%"))))
  end
  local ran = assert(Child.run(argv, { cwd = from, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) }))
  assert(ran.ok, tostring(ran.stderr))
  local want = (table.concat(wanted, "\n"):gsub("@", (tmp:gsub("%%", "%%%%")))) .. "\n"
  assert(ran.stdout == want, "got:\n" .. ran.stdout! .. "want:\n" .. want .. tostring(ran.stderr))
end

--- As `says`, in the program itself and in one that it starts after the steps of `before`.
local function both(tmp: string, before: {string}, after: {string}, wanted: {string}, from?: string)
  local here: mut {string} = {}
  local child: mut {string} = {}
  for _, word in ipairs(before) do
    here[#here + 1] = word
    child[#child + 1] = word
  end
  child[#child + 1] = "run"
  for _, word in ipairs(after) do
    here[#here + 1] = word
    child[#child + 1] = word
  end
  says(tmp, here, wanted, from)
  says(tmp, child, wanted, from)
end

--- The directory `tmp` by its name with no link, with some files.
local function prepared(tmp: string): string
  local real = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(real .. "/a/in"))
  assert(Fs.mkdirs(real .. "/b"))
  assert(Fs.mkdirs(real .. "/ns"))
  assert(Fs.write(real .. "/a/f", "of a"))
  assert(Fs.write(real .. "/a/in/g", "in a"))
  assert(Fs.write(real .. "/b/f", "of b"))
  assert(Fs.symlink(real .. "/b", real .. "/a/far"))
  assert(Fs.symlink("in/g", real .. "/a/near"))
  return real
end

local function test_a_directory_of_the_system_is_at_two_names(tmp: string)
  local at = prepared(tmp)
  both(at, { "bind", "@/a", "@/b", "bind", "@/a", "@/x/y" },
    { "cat", "@/b/f", "cat", "@/x/y/near", "cat", "@/x/y/far/f", "ls", "@/x", "real", "@/x/y/in/../near", "put", "@/x/y/new", "text",
      "cat", "@/a/new", "cd", "@/x/y/in", "cwd", "cat", "g", "cat", "../f" },
    { "of a", "in a", "of a", "y", "@/x/y/in/g", "text", "@/x/y/in", "in a", "of a" })
end

local function test_an_unmount_brings_back_what_was_there(tmp: string)
  local at = prepared(tmp)
  both(at, { "serve", "@/b", "bind", "@/b/sub", "@/x", "cat", "@/b/f", "unmount", "@/b" }, { "cat", "@/b/f", "cat", "@/x/deep" },
    { "@/b/f: No such file or directory", "of b", "served sub/deep" })
  says(at, { "unmount", "@/b", "unmount", "/", "bind", "@/none", "@/b", "bind", "@/a/f", "@/b", "bind", "a", "@/b", "bind", "@/a", "@/x/y",
    "unmount", "@/x", "unmount", "@/x/y", "ls", "@/x" },
    { "@/b: nothing is mounted there", "/: the root stays", "bind @/none @/b: No such file or directory",
      "bind @/a/f @/b: Not a directory", "bind a @/b: Invalid argument", "@/x: nothing is mounted there", "@/x: No such file or directory" })
end

--- What is mounted in a directory is in it at its other name too, and goes with that name.
local function test_mounts_in_a_directory_go_with_it(tmp: string)
  local at = prepared(tmp)
  both(at, { "serve", "@/m/one", "mkdir", "@/m", "volume", "@/v.db", "@/m/two", "put", "@/m/two/f", "kept", "bind", "@/m", "@/x" },
    { "ls", "@/x", "cat", "@/x/one/body", "cat", "@/x/two/f", "unmount", "@/x", "ls", "@/m", "ls", "@/x" },
    { "one two", "served body", "kept", "one two", "@/x: No such file or directory" })
end

--- Runs the way of Inferno's `runrstyx`: only what was bound into the folder is left.
local function test_a_new_root_has_only_what_is_in_it(tmp: string)
  local at = prepared(tmp)
  assert(Fs.write(at .. "/ns/new", ""))
  both(at, { "serve", "@/m/one", "serve", "@/m/other", "mkdir", "@/m", "volume", "@/v.db", "@/m/two", "mkdir", "@/m/two/d", "put", "@/m/two/d/f", "kept",
    "bind", "@/m/one", "@/ns/mnt/one", "bind", "@/m/two/d", "@/ns/mnt/two", "bind", "@/a", "@/ns/home", "bind", "@/ns", "/" },
    { "ls", "/", "ls", "/mnt", "cat", "/mnt/one/sub/deep", "cat", "/mnt/two/f", "cat", "/home/near", "cat", "/home/far/f", "ls", "@/m",
      "cat", "@/a/f", "ls", "/..", "cwd", "put", "/new", "text", "ls", "/", "start", "/bin/sh", "real", "/home/../mnt/two/f", "unmount", "/" },
    { "home mnt new", "one two", "served sub/deep", "kept", "in a", "/home/far/f: No such file or directory", "@/m: No such file or directory",
      "@/a/f: No such file or directory", "home mnt new", "/", "home mnt new", "child: start: /bin/sh: No such file or directory",
      "/mnt/two/f", "/: the root stays" })
  assert(Fs.read(at .. "/ns/new") == "text")
end

--- The current directory has the name that it had, if the new root has it.
local function test_the_current_directory_of_a_new_root(tmp: string)
  local at = prepared(tmp)
  both(at, { "cd", "@/a/in", "bind", "@/a", "@/ns@/a", "bind", "@/ns", "/" }, { "cwd", "cat", "g", "cat", "../f", "cd", "/", "cat", "@/b/f" },
    { "@/a/in", "in a", "of a", "@/b/f: No such file or directory" })
end

--- A root of files that no other program can have is empty in one that is started, and does not show the system's.
local function test_a_root_in_memory_is_empty_in_another_program(tmp: string)
  local at = prepared(tmp)
  says(at, { "memory", "@/m", "put", "@/m/f", "mine", "bind", "@/a", "@/m/a", "bind", "@/m", "/", "ls", "/", "cat", "/f", "run", "ls", "/", "cwd",
    "cat", "/a/f", "cat", "@/a/f", "put", "/f", "" },
    { "a f", "mine", "a", "/", "of a", "@/a/f: No such file or directory", "/f: Read-only file system" })
  says(at, { "serve", "@/m/one", "bind", "@/m", "/", "ls", "/", "run", "ls", "/", "cat", "/one/body" }, { "one", "one", "served body" })
end

--- The names of the databases that are open, and of those of the volumes, stay as they were for SQLite and the volumes.
local function test_databases_outlive_their_names(tmp: string)
  local at = prepared(tmp)
  says(at, { "keep", "@/b/one.db", "bind", "@/a", "@/ns/a", "bind", "@/ns", "/", "row", "row" }, { "2", "3" })
  says(at, { "volume", "@/v.db", "@/v", "keep", "@/v/two.db", "bind", "@/v", "@/ns/b", "bind", "@/ns", "/", "row", "ls", "/b", "row", "run",
    "keep", "/b/two.db", "row", "bind", "/b", "/", "row", "ls", "/" },
    { "2", "two.db two.db-journal", "3", "5", "6", "two.db two.db-journal" })
  -- One that lies in another volume, which the new root does not have.
  both(at, { "volume", "@/v.db", "@/v", "volume", "@/v/w.db", "@/w", "put", "@/w/f", "deep", "bind", "@/w", "@/ns/w", "bind", "@/ns", "/" },
    { "cat", "/w/f", "ls", "/", "put", "/w/f", "deeper", "cat", "/w/f", "run", "cat", "/w/f" }, { "deep", "w", "deeper", "deeper" })
end

--- What is mounted after a new root is there too, and is told on.
local function test_mounts_under_a_new_root(tmp: string)
  local at = prepared(tmp)
  both(at, { "bind", "@/a", "@/ns/a", "bind", "@/b", "@/ns/tmp", "bind", "@/ns", "/", "serve", "/srv/one", "volume", "/a/v.db", "/v", "put", "/v/f", "new",
    "volume", "/v/w.db", "/w", "put", "/w/f", "newer", "bind", "/a", "/ns/a", "bind", "/w", "/ns/w", "bind", "/srv", "/ns/srv", "bind", "/ns", "/" },
    { "ls", "/", "cat", "/a/f", "cat", "/w/f", "cat", "/srv/one/body" }, { "a srv w", "of a", "newer", "served body" })
end

--- A program that another takes the place of hands on its names too.
local function test_what_a_program_becomes_has_its_names(tmp: string)
  local at = prepared(tmp)
  says(at, { "bind", "@/a", "@/ns/a", "bind", "@/ns", "/", "cd", "/a/in", "become", "cwd", "cat", "g", "ls", "/" }, { "/a/in", "in a", "a" })
end

--- A link in a directory with one name leads to what the new names have.
local function test_a_link_leads_to_the_new_names(tmp: string)
  local at = prepared(tmp)
  both(at, { "bind", "@/a/in", "@/b" }, { "cat", "@/a/far/g", "real", "@/a/far/g", "ls", "@/a/far", "cat", "@/a/near" }, { "in a", "@/b/g", "g", "in a" })
  -- Also on the way out of one, and beside a mount beneath a link.
  assert(Fs.mkdirs(at .. "/x/d"))
  assert(Fs.mkdirs(at .. "/x/b"))
  assert(Fs.write(at .. "/x/b/f", "of x"))
  assert(Fs.symlink("x/d", at .. "/l"))
  assert(Fs.symlink("../b", at .. "/x/d/ln"))
  assert(Fs.symlink("new", at .. "/m"))
  both(at, { "bind", "@/a/in", "@/l/sub", "bind", "@/a", "@/b", "bind", "@/a", "@/new" },
    { "cat", "@/l/ln/f", "cat", "@/l/sub/g", "cat", "@/x/d/sub/g", "cat", "@/m/../b/f", "cat", "@/m/f", "cat", "@/m/f/" },
    { "of x", "in a", "in a", "of a", "of a", "@/m/f/: Not a directory" })
  both(at, { "volume", "@/v.db", "@/v", "put", "@/v/f", "of v", "bind", "@/v", "@/new" }, { "cat", "@/m/f", "cat", "@/m/f/" }, { "of v", "@/m/f/: Not a directory" })
end

--- The name that a bind gave is not removed or moved, as its directory has another one.
local function test_a_bound_name_is_not_removed(tmp: string)
  local at = prepared(tmp)
  says(at, { "bind", "@/a/in", "@/b", "remove", "@/b", "clear", "@/b", "move", "@/b", "@/c", "move", "@/ns", "@/b", "cat", "@/a/in/g", "move", "@/b/g", "@/b/h", "ls", "@/a/in" },
    { "Resource busy", "@/b: Resource busy", "@/b: rename to @/c: Resource busy", "@/ns: rename to @/b: Resource busy", "in a", "h" })
end

--- A union has the names of each directory, and the first that has one gives it whole.
local function test_a_union_has_the_names_of_both(tmp: string)
  local at = prepared(tmp)
  assert(Fs.mkdirs(at .. "/own/in"))
  assert(Fs.write(at .. "/own/f", "own"))
  assert(Fs.write(at .. "/own/in/h", "own in"))
  assert(Fs.mkdirs(at .. "/a/more"))
  both(at, { "join", "bc", "@/own", "@/a" },
    { "ls", "@/a", "dirs", "@/a", "cat", "@/a/f", "ls", "@/a/in", "cat", "@/a/near", "real", "@/a/in/h", "put", "@/a/new/x", "", "mkdir", "@/a/new", "put",
      "@/a/new/x", "made", "ls", "@/own", "put", "@/a/in/i", "", "ls", "@/own/in", "cd", "@/a/in", "cwd", "ls", "..", "put", "../more/m", "kept",
      "clear", "@/a/new", "ls", "@/own", "clear", "@/a/in/i" },
    { "f far in more near", "in more", "own", "h", "@/a/near: No such file or directory", "@/a/in/h", "@/a/new/x: No such file or directory", "f in new", "h i",
      "@/a/in", "f far in more near new", "f in" })
  assert(Fs.read(at .. "/a/more/m") == "kept")
  both(at, { "join", "a", "@/own", "@/a", "join", "a", "@/b", "@/a" }, { "cat", "@/a/f", "ls", "@/a/in", "put", "@/a/f", "of a", "cat", "@/a/f" },
    { "of a", "g", "of a" })
end

--- A new name is made in what was there, or in a directory before it that was bound with `creates`.
local function test_where_a_new_name_is_made(tmp: string)
  local at = prepared(tmp)
  assert(Fs.mkdirs(at .. "/own"))
  local makes = { "put", "@/b/n", "x", "mkdir", "@/b/d", "link", "n", "@/b/l", "volume", "@/b/v.db", "@/v", "ls", "@/own", "clear", "@/b/n", "clear", "@/b/d", "clear", "@/b/l",
    "clear", "@/b/v.db", "clear", "@/b/v.db-wal", "clear", "@/b/v.db-locks" }
  local made = "d l n v.db v.db-locks v.db-wal"
  both(at, { "join", "b", "@/own", "@/b" }, makes, { "" })
  both(at, { "join", "bc", "@/own", "@/b" }, makes, { made })
  both(at, { "join", "ac", "@/own", "@/b" }, makes, { "" })
  -- A later bind leaves it so, and a second one of a directory says it for the first one too.
  both(at, { "join", "bc", "@/own", "@/b", "join", "b", "@/a", "@/b" }, makes, { made })
  both(at, { "join", "b", "@/own", "@/b", "join", "ac", "@/own", "@/b" }, makes, { made })
  -- If nothing was there, the directory is alone.
  both(at, { "join", "b", "@/own", "@/x/y" }, { "put", "@/x/y/n", "x", "ls", "@/own", "clear", "@/x/y/n" }, { "n" })
  says(at, { "volume", "@/w.db", "@/w", "mkdir", "@/w/one", "mkdir", "@/w/two", "join", "b", "@/w/one", "@/w/two", "keep", "@/w/two/new.db", "ls", "@/w/one" }, { "" })
end

--- A name that is renamed stays in its directory, and there takes the place of a later one's.
local function test_a_rename_in_a_union(tmp: string)
  local at = prepared(tmp)
  assert(Fs.mkdirs(at .. "/own"))
  local function steps(own: string, a: string)
    says(at, { "volume", "@/v.db", "@/v", "mkdir", "@/v/own", "mkdir", "@/v/a", "put", own .. "/mine", "mine", "put", a .. "/yours", "yours", "put", a .. "/other", "other",
      "join", "bc", own, a, "move", a .. "/mine", a .. "/other", "cat", a .. "/other", "ls", own, "move", a .. "/yours", a .. "/his", "ls", own, "ls", a,
      "remove", own, "clear", a .. "/other", "cat", a .. "/other", "unmount", a, "ls", a },
      { "mine", "other", "other", "his other", "Directory not empty", "other", "his other" })
  end
  steps("@/own", "@/ns")
  steps("@/v/own", "@/v/a")
  assert(Fs.remove_tree(at .. "/v.db"))
  assert(Fs.remove_tree(at .. "/v.db-wal"))
  assert(Fs.remove_tree(at .. "/v.db-locks"))
  assert(Fs.remove_tree(at .. "/ns"))
  assert(Fs.mkdirs(at .. "/ns"))
  steps("@/v/own", "@/ns")
end

--- A rename in a union refuses what one in a directory does.
local function test_a_refused_rename_in_a_union(tmp: string)
  local at = prepared(tmp)
  assert(Fs.mkdirs(at .. "/own/d"))
  assert(Fs.write(at .. "/own/mine", "mine"))
  both(at, { "join", "b", "@/own", "@/a" }, { "new", "@/a/mine", "@/a/f", "move", "@/a/mine", "@/a/in", "move", "@/a/d", "@/a/f", "move", "@/a/d", "@/a/in", "new",
    "@/a/mine", "@/a/mine2", "ls", "@/own", "move", "@/a/mine2", "@/a/mine", "ls", "@/own", "cat", "@/a/f" },
    { "File exists", "@/a/mine: rename to @/a/in: Is a directory", "@/a/d: rename to @/a/f: Not a directory", "@/a/d: rename to @/a/in: Directory not empty",
      "d mine2", "d mine", "of a" })
  both(at, { "join", "b", "@/own", "@/a" }, { "move", "@/a/none", "@/a/in", "new", "@/a/none", "@/a/f", "move", "@/a/mine", "@/a/in/." },
    { "@/a/none: rename to @/a/in: No such file or directory", "No such file or directory", "@/a/mine: rename to @/a/in/.: Resource busy" })
end

--- A directory of a union that is gone takes nothing with it.
local function test_a_directory_of_a_union_is_gone(tmp: string)
  local at = prepared(tmp)
  for _, how in ipairs({ "b", "ac" }) do
    both(at, { "mkdir", "@/own", "join", how, "@/own", "@/a", "clear", "@/own" },
      { "cat", "@/a/f", "ls", "@/a", "save", "@/a/n", "new text", "cat", "@/a/n", "clear", "@/a/n", "cd", "@/a", "cat", "in/g" },
      { "of a", "f far in near", "new text", "in a" })
  end
end

--- A file hides a directory of a later one, and a link leads to a union.
local function test_hidden_directories_and_links_to_a_union(tmp: string)
  local at = prepared(tmp)
  assert(Fs.mkdirs(at .. "/own"))
  assert(Fs.write(at .. "/own/in", "a file"))
  assert(Fs.symlink("a", at .. "/l"))
  both(at, { "join", "b", "@/own", "@/a" }, { "dirs", "@/a", "cat", "@/a/in" }, { "", "a file" })
  both(at, { "join", "b", "@/own", "@/l" }, { "unmount", "@/l", "ls", "@/a" }, { "f far in near" })
  both(at, { "serve", "@/a/sub", "join", "a", "@/b", "@/l" }, { "ls", "@/l/sub", "ls", "@/l", "ls", "@/a" }, { "body sub", "f far in near sub", "f far in near sub" })
end

--- What is made in a directory of a union after the bind is there at once, also in a program that was started before.
local function test_a_later_name_is_in_the_union(tmp: string)
  local at = prepared(tmp)
  assert(Fs.mkdirs(at .. "/own"))
  both(at, { "join", "b", "@/own", "@/a" }, { "cat", "@/a/f", "put", "@/own/f", "later", "cat", "@/a/f", "ls", "@/a", "clear", "@/own/f", "cat", "@/a/f" },
    { "of a", "later", "f far in near", "of a" })
end

--- Mounts in the directories are names as theirs are, and a union can be bound as a whole.
local function test_mounts_in_a_union(tmp: string)
  local at = prepared(tmp)
  both(at, { "serve", "@/m/one", "serve", "@/a/in", "volume", "@/v.db", "@/v", "put", "@/v/f", "of v", "mkdir", "@/v/one", "put", "@/v/one/f", "deep",
    "join", "b", "@/m", "@/v", "join", "a", "@/a", "@/v", "join", "a", "@/v", "@/b", "bind", "@/v", "@/x/y" },
    { "ls", "@/v", "cat", "@/v/f", "cat", "@/v/one/body", "cat", "@/v/in/body", "ls", "@/b", "cat", "@/b/f", "cat", "@/b/one/body", "ls", "@/x/y", "cat", "@/x/y/one/body",
      "cat", "@/x/y/f", "unmount", "@/v", "cat", "@/v/one/body", "cat", "@/x/y/near" },
    { "f far in near one", "of v", "served body", "served body", "f far in near one", "of b", "served body", "f far in near one", "served body", "of v",
      "@/v/one/body: No such file or directory", "@/x/y/near: No such file or directory" })
  -- With "after", a mount is hidden by a name that is there.
  both(at, { "serve", "@/m/in", "join", "a", "@/m", "@/a" }, { "cat", "@/a/in/g", "ls", "@/a" }, { "in a", "f far in near" })
end

--- A question can be a trip to another program, so a name that is in a later directory costs one.
local function test_a_union_asks_once_for_a_name(tmp: string)
  local at = prepared(tmp)
  says(at, { "serve", "@/m", "join", "b", "@/m", "@/a", "asked", "cat", "@/a/f", "asked", "cat", "@/a/in/g", "asked" },
    { "", "of a", "f 1", "in a", "in 1" })
end

local function test_a_union_in_a_new_root_and_at_the_root(tmp: string)
  local at = prepared(tmp)
  assert(Fs.mkdirs(at .. "/own"))
  assert(Fs.write(at .. "/own/f", "own"))
  both(at, { "join", "bc", "@/own", "@/a", "bind", "@/a", "@/ns/a", "bind", "@/ns", "/" },
    { "ls", "/a", "cat", "/a/f", "cat", "/a/in/g", "put", "/a/n", "x", "move", "/a/n", "/a/o", "ls", "/a", "clear", "/a/o" },
    { "f far in near", "own", "in a", "f far in near o" })
  both(at, { "join", "b", "@/own", "/" }, { "cat", "/f", "cat", "@/a/f", "cwd" }, { "own", "of a", assert(sys.getcwd()) })
end
