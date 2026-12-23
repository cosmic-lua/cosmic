--- [`Fs.dir`]: a directory reached with no link on its path, and acted on one name at a time, never through a link.
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

--- `tmp` by its real name, so no part of it is a link.
local function real(tmp: string): string
  return (assert(sys.realpath(tmp)))
end

--- A held directory reads, writes, makes and describes the names in it.
local function test_a_dir_acts_on_the_names_in_it(tmp: string)
  local root = real(tmp)
  local d <close> = assert(Fs.dir(root))
  assert(d.path == root)
  assert(d:write("note.txt", "kept"))
  assert(assert(d:read("note.txt")) == "kept")
  assert(assert(Fs.read(root .. "/note.txt")) == "kept")
  assert(d:write("note.txt", "again", 0x180))
  assert(assert(d:read("note.txt")) == "again")
  local st = assert(assert(d:status("note.txt")).stat)
  assert(st.kind == "file" and (st.mode & 0x1ff) == 0x180, tostring(st.mode))
  local gone = assert(d:status("absent"))
  assert(not gone.exists)
  assert(d:mkdir("inner"))
  local inner <close> = assert(d:dir("inner"))
  assert(inner.path == root .. "/inner")
  assert(inner:write("a", "alpha"))
  assert(assert(Fs.read(root .. "/inner/a")) == "alpha")
  -- No temporary file is left beside what was written.
  local names = assert(Fs.list(root))
  for _, name in ipairs(names) do
    assert(not name:find(".writing.", 1, true), name)
  end
end

--- A link on the path, its last part included, or at a name is met, never followed.
local function test_a_dir_never_follows_a_link(tmp: string)
  local root = real(tmp)
  assert(Fs.mkdirs(root .. "/inside"))
  assert(Fs.mkdirs(root .. "/outside"))
  assert(Fs.write(root .. "/outside/secret", "no"))
  assert(Fs.symlink(root .. "/outside", root .. "/inside/away"))
  assert(Fs.symlink(root .. "/outside/secret", root .. "/inside/file"))
  assert(Fs.symlink(root .. "/inside", root .. "/hop"))
  -- On the path, a part or the last one.
  local through, through_why = Fs.dir(root .. "/hop/away")
  assert(through == nil and through_why.errno == sys.ELOOP, tostring(through_why))
  local last, last_why = Fs.dir(root .. "/inside/away")
  assert(last == nil and last_why.errno == sys.ELOOP, tostring(last_why))
  -- At a name.
  local d <close> = assert(Fs.dir(root .. "/inside"))
  local read, read_why = d:read("file")
  assert(read == nil and read_why.errno == sys.ELOOP, tostring(read_why))
  local wrote, write_why = d:write("file", "over")
  -- The rename replaces the link itself, and the file it named is as it was.
  assert(wrote, tostring(write_why))
  assert(assert(Fs.read(root .. "/outside/secret")) == "no")
  assert(assert(assert(d:status("file")).stat).kind == "file")
  assert(assert(assert(d:status("away")).stat).kind == "link")
  local into, into_why = d:dir("away")
  assert(into == nil and into_why.errno == sys.ELOOP, tostring(into_why))
  local made, made_why = d:mkdir("away")
  assert(not made and made_why.errno == sys.EEXIST, tostring(made_why))
end

--- A name is one entry: "/", "." and ".." are refused.
local function test_a_dir_takes_one_name(tmp: string)
  local root = real(tmp)
  assert(Fs.mkdirs(root .. "/a/b"))
  local d <close> = assert(Fs.dir(root .. "/a"))
  for _, name in ipairs({ "", ".", "..", "b/c", "../a" }) do
    local read, why = d:read(name)
    assert(read == nil and why.errno == sys.EINVAL, name .. ": " .. tostring(why))
    local into, into_why = d:dir(name)
    assert(into == nil and into_why.errno == sys.EINVAL, name .. ": " .. tostring(into_why))
  end
  d:close()
  local closed, closed_why = d:read("b")
  assert(closed == nil and tostring(closed_why):find("closed", 1, true) ~= nil, tostring(closed_why))
end

--- Only a file is read: a directory, or a pipe, which would wait for a writer, is refused at once.
local function test_a_dir_reads_files_alone(tmp: string)
  local root = real(tmp)
  assert(Fs.mkdirs(root .. "/sub"))
  local d <close> = assert(Fs.dir(root))
  local read, why = d:read("sub")
  assert(read == nil and tostring(why):find("no file (dir)", 1, true) ~= nil, tostring(why))
  local made, _ = sys.mkfifo(root .. "/pipe", 0x1a4)
  if made then
    local piped, piped_why = d:read("pipe")
    assert(piped == nil and tostring(piped_why):find("no file", 1, true) ~= nil, tostring(piped_why))
  end
end

--- A name as long as a name may be is written: the temporary file's name does not grow with it.
local function test_a_dir_writes_the_longest_name(tmp: string)
  local root = real(tmp)
  local d <close> = assert(Fs.dir(root))
  local long = string.rep("n", 255)
  assert(d:write(long, "x"))
  assert(assert(d:read(long)) == "x")
end

--- sys.unlinkat removes one name, a link as itself, from a held directory; a name of more than one part is EINVAL.
local function test_unlinkat_removes_one_name(tmp: string)
  local root = real(tmp)
  assert(Fs.write(root .. "/kept", "k"))
  assert(Fs.symlink(root .. "/kept", root .. "/link"))
  local dir = assert(sys.open_dir(root))
  assert(sys.unlinkat(dir, "link"))
  assert(assert(Fs.read(root .. "/kept")) == "k")
  local _, _, errno = sys.unlinkat(dir, "a/b")
  assert(errno == sys.EINVAL, tostring(errno))
  local _, _, gone = sys.unlinkat(dir, "link")
  assert(gone == sys.ENOENT, tostring(gone))
  assert(sys.close(dir))
end

--- A held directory removes an empty directory, never a link to one, and
--- makes a link at one name; a name of more than one part is EINVAL.
local function test_a_dir_removes_directories_and_makes_links(tmp: string)
  local root = real(tmp)
  assert(Fs.mkdirs(root .. "/empty"))
  assert(Fs.mkdirs(root .. "/outside/inner"))
  assert(Fs.symlink(root .. "/outside/inner", root .. "/link"))
  local d <close> = assert(Fs.dir(root))
  assert(d:rmdir("empty"))
  assert(not assert(Fs.status(root .. "/empty")).exists)
  local refused, why = d:rmdir("link")
  assert(refused == nil and why.errno == sys.ENOTDIR, tostring(why))
  assert(assert(Fs.status(root .. "/outside/inner")).is_dir)
  assert(d:symlink("to/somewhere", "made"))
  assert(Fs.readlink(root .. "/made") == "to/somewhere")
  assert(d:readlink("made") == "to/somewhere")
  local no_link, no_link_why = d:readlink("outside")
  assert(no_link == nil and no_link_why.errno == sys.EINVAL, tostring(no_link_why))
  local _, _, lerrno = sys.readlinkat(d.fd, "outside/../link")
  assert(lerrno == sys.EINVAL, tostring(lerrno))
  local _, _, errno = sys.symlinkat("x", d.fd, "a/b")
  assert(errno == sys.EINVAL, tostring(errno))
  local _, _, rerrno = sys.rmdirat(d.fd, "../x")
  assert(rerrno == sys.EINVAL, tostring(rerrno))
end

--- What a descriptor holds is removed by the name it has now, and nothing that stands where it was.
local function test_what_a_descriptor_holds_is_removed_where_it_was_moved(tmp: string)
  local root = real(tmp)
  assert(Fs.mkdirs(root .. "/a/empty"))
  assert(Fs.mkdirs(root .. "/a/full/inner"))
  assert(Fs.write(root .. "/a/file", "held"))
  local function hold(name: string): integer
    return (assert(sys.open(root .. "/a/" .. name, sys.O_RDONLY | sys.O_NOFOLLOW)))
  end
  local file, empty, full = hold("file"), hold("empty"), hold("full")
  local _ <close> = Defer.new(function()
    for _, fd in ipairs({ file, empty, full }) do
      local _, _ = sys.close(fd)
    end
  end)
  -- The file moves alone, and then the directory above both does.
  assert(sys.rename(root .. "/a/file", root .. "/a/moved"))
  assert(Fs.write(root .. "/a/file", "another"))
  assert(sys.rename(root .. "/a", root .. "/b"))
  assert(Fs.mkdirs(root .. "/a/empty"))
  assert(sys.remove_held(file, root .. "/a/file"))
  assert(sys.remove_held(empty, root .. "/a/empty"))
  assert(Fs.read(root .. "/b/file") == "another" and not assert(Fs.status(root .. "/b/moved")).exists)
  assert(assert(Fs.status(root .. "/a/empty")).is_dir and not assert(Fs.status(root .. "/b/empty")).exists)
  -- Of a file with a second link, the name it was opened by goes and the other stays.
  assert(Fs.write(root .. "/first", "linked"))
  local linked = assert(sys.open(root .. "/first", sys.O_RDONLY))
  assert(sys.link(root .. "/first", root .. "/second"))
  assert(sys.remove_held(linked, root .. "/first"))
  assert(sys.close(linked))
  assert(not assert(Fs.status(root .. "/first")).exists and Fs.read(root .. "/second") == "linked")
  -- A link that stands where it was, to another link of the file, is not followed.
  local moved = assert(sys.open(root .. "/second", sys.O_RDONLY))
  assert(sys.link(root .. "/second", root .. "/other"))
  assert(sys.rename(root .. "/second", root .. "/third"))
  assert(sys.symlink("other", root .. "/second"))
  assert(sys.remove_held(moved, root .. "/second"))
  assert(sys.close(moved))
  assert(sys.readlink(root .. "/second") == "other", "the link is not removed")
  assert(assert(Fs.status(root .. "/other")).exists ~= assert(Fs.status(root .. "/third")).exists, "one name goes")
  local _, _, errno = sys.remove_held(full, root .. "/a/full")
  assert(errno == sys.ENOTEMPTY, tostring(errno))
  local again, _ = sys.remove_held(file, root .. "/a/file")
  assert(not again, "a file with no name left is not removed again")
end

--- A held directory removes one name, a link as itself, and changes the mode of a file through the descriptor of that file.
local function test_a_dir_removes_and_changes_modes(tmp: string)
  local root = real(tmp)
  assert(Fs.mkdirs(root .. "/outside"))
  assert(Fs.write(root .. "/outside/secret", "no", 0x1a4))
  assert(Fs.symlink(root .. "/outside/secret", root .. "/link"))
  assert(Fs.write(root .. "/file", "f", 0x1a4))
  assert(Fs.mkdirs(root .. "/sub"))
  local d <close> = assert(Fs.dir(root))
  -- The mode is set outright, whatever the umask, and a link at the name is met, not followed.
  assert(d:chmod("file", 0x1ed))
  assert((assert(Fs.stat(root .. "/file")).mode & 0xfff) == 0x1ed)
  local linked, _ = d:chmod("link", 0x1ff)
  assert(linked == nil)
  assert((assert(Fs.stat(root .. "/outside/secret")).mode & 0xfff) == 0x1a4)
  local dir_mode, dir_why = d:chmod("sub", 0x1ff)
  assert(dir_mode == nil and tostring(dir_why):find("no file", 1, true) ~= nil)
  -- A file with no permission at all is changed too: the file is not opened to read.
  assert(Fs.write(root .. "/sealed", "s", 0))
  assert(d:chmod("sealed", 0x180))
  assert((assert(Fs.stat(root .. "/sealed")).mode & 0xfff) == 0x180)
  assert(d:chmod("sealed", 0))
  assert((assert(Fs.stat(root .. "/sealed")).mode & 0xfff) == 0)
  assert(d:chmod("sealed", 0x1a4))
  assert(d:remove("sealed"))
  -- A link is removed as itself; a directory is not removed.
  assert(d:remove("link"))
  assert(assert(Fs.read(root .. "/outside/secret")) == "no")
  assert(not assert(Fs.status(root .. "/link")).exists)
  assert(d:remove("file"))
  local twice, _ = d:remove("file")
  assert(twice == nil)
  local removed_dir, _ = d:remove("sub")
  assert(removed_dir == nil)
  assert(assert(Fs.status(root .. "/sub")).is_dir)
  -- A write with a mode sets exactly those bits on the file it leaves.
  assert(d:write("exact", "x", 0x1ff))
  assert((assert(Fs.stat(root .. "/exact")).mode & 0xfff) == 0x1ff)
  d:close()
  local closed_remove, _ = d:remove("x")
  assert(closed_remove == nil)
  local closed_chmod, _ = d:chmod("x", 0x1a4)
  assert(closed_chmod == nil)
end
