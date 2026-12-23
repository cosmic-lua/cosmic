--- cosmic.git's checkout against I/O failures the checked core's fault
--- points make: a write or a rename that fails as on a full disk, while
--- the files are staged and after. Another core has no fault points, so
--- this module requires `checked`.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }

local loose = GitFixture.loose
local loose_commit = GitFixture.loose_commit

--- The writes a fast-forward makes before it stages a file: the ref's lock
--- and ORIG_HEAD's.
local LOCK_WRITES <const> = 2

--- The worktree holds the files of `oid` and nothing else, status clean.
local function matches(repo: Git.Repo, root: string, oid: string)
  local files = assert(repo:files(oid))
  for path, e in pairs(files) do
    assert(Fs.read(root .. "/" .. path) == assert(repo:read(e.oid)).data, path)
  end
  local listed = assert(Fs.walk(root, { skip = function(path: string): boolean
    return path == ".git"
  end }))
  for _, path in ipairs(listed) do
    assert(files[path] ~= nil, "left in the worktree: " .. path)
  end
  local st = assert(repo:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, "status is not clean")
end

--- A repository whose HEAD is a first commit of a.txt and gone/x.txt, and
--- a later commit that changes a.txt, adds d/e.txt and z.txt, and drops
--- gone/.
local function two_commits(tmp: string): (Git.Repo, string, string, string)
  local root = tmp .. "/r"
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  local repo = assert(Git.open(root))
  local gone = loose(root, "tree", "100644 x.txt\0" .. Codec.unhex(loose(root, "blob", "x\n"))!)
  local first = loose_commit(root, { { "100644", "a.txt", loose(root, "blob", "text\n") }, { "40000", "gone", gone } })
  local got, why = repo:fast_forward(first, WHO)
  assert(got == first, tostring(why))
  local later = loose_commit(root, { { "100644", "a.txt", loose(root, "blob", "new\n") },
    { "40000", "d", loose(root, "tree", "100644 e.txt\0" .. Codec.unhex(loose(root, "blob", "e\n"))!) },
    { "100644", "z.txt", loose(root, "blob", "z\n") } }, first)
  return repo, root, first, later
end

--- A write that fails while the files are staged (each is one write)
--- changes nothing: what was staged before it, and the directory made for
--- d/e.txt, are taken out, a.txt keeps its text, the removal never runs,
--- and HEAD and the index stay.
local function test_a_failure_while_staging_changes_nothing(tmp: string)
  assert(#"trial" == 4, "broken for a trial")
  local repo, root, first, later = two_commits(tmp)
  for skip = 0, 2 do
    testing.fail_at("write", LOCK_WRITES + skip)
    local got, why = repo:fast_forward(later, WHO)
    assert(not testing.fail_at(), "staged write " .. tostring(skip) .. " was never made")
    assert(got == nil, "the fast-forward did not fail at staged write " .. tostring(skip))
    assert(tostring(why):find("space", 1, true) ~= nil, tostring(why))
    assert(tostring(why):find(".cosmic-checkout-", 1, true) ~= nil, "no staged write failed: " .. tostring(why))
    assert(repo:head() == first)
    matches(repo, root, first)
  end
  local got, why = repo:fast_forward(later, WHO)
  assert(got == later, tostring(why))
  matches(repo, root, later)
end

--- A rename that fails in the swap, after the removals, leaves no staged
--- file behind: the worktree may be partly moved, but nothing it did not
--- ask for stands in it.
local function test_a_failure_in_the_swap_leaves_no_staged_file(tmp: string)
  local repo, root, _, later = two_commits(tmp)
  testing.fail_at("renameat", 1)
  local got, _ = repo:fast_forward(later, WHO)
  assert(not testing.fail_at(), "the swap's second rename was never made")
  assert(got == nil)
  for _, path in ipairs(assert(Fs.walk(root, { skip = function(path: string): boolean
    return path == ".git"
  end }))) do
    assert(path:find(".cosmic-checkout-", 1, true) == nil, "a staged file stayed: " .. path)
  end
end

--- No name a checkout stages, of a file or a directory, stands beneath
--- `root`.
local function no_staged_name(root: string)
  assert(Fs.walk(root, { skip = function(path: string, name: string): boolean
    assert(name:find(".cosmic-checkout-", 1, true) == nil, "a staged name stayed: " .. path)
    return path == ".git"
  end }))
end

--- A file that becomes a directory (f to f/b.txt and f/c/d.txt, g to
--- g/y) has the directory staged whole beside it: a write that fails
--- while staging changes nothing, and a rename that fails later, as a
--- staged write or directory takes its place, leaves no staged name,
--- and HEAD where it was.
local function test_a_file_that_becomes_a_directory_is_staged(tmp: string)
  local root = tmp .. "/r"
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  local repo = assert(Git.open(root))
  local first = loose_commit(root, { { "100644", "a.txt", loose(root, "blob", "text\n") },
    { "100644", "f", loose(root, "blob", "file\n") }, { "100644", "g", loose(root, "blob", "gee\n") } })
  assert(repo:fast_forward(first, WHO) == first)
  local c = loose(root, "tree", "100644 d.txt\0" .. Codec.unhex(loose(root, "blob", "d\n"))!)
  local f = loose(root, "tree", "100644 b.txt\0" .. Codec.unhex(loose(root, "blob", "b\n"))! ..
      "40000 c\0" .. Codec.unhex(c)!)
  local g = loose(root, "tree", "100644 y\0" .. Codec.unhex(loose(root, "blob", "y\n"))!)
  local later = loose_commit(root, { { "100644", "a.txt", loose(root, "blob", "new\n") }, { "40000", "f", f },
    { "40000", "g", g } }, first)
  -- Four staged writes: a.txt, f/b.txt, f/c/d.txt and g/y.
  for skip = 0, 3 do
    testing.fail_at("write", LOCK_WRITES + skip)
    local got, why = repo:fast_forward(later, WHO)
    assert(not testing.fail_at(), "staged write " .. tostring(skip) .. " was never made")
    assert(got == nil and repo:head() == first, "the fast-forward did not fail at staged write " .. tostring(skip))
    assert(tostring(why):find(".cosmic-checkout-", 1, true) ~= nil, "no staged write failed: " .. tostring(why))
    matches(repo, root, first)
    no_staged_name(root)
  end
  -- Four swaps (the first and those into staged directories), then each
  -- staged directory's: f's, then g's.
  for skip = 0, 5 do
    testing.fail_at("renameat", skip)
    local got, _ = repo:fast_forward(later, WHO)
    assert(not testing.fail_at(), "rename " .. tostring(skip) .. " was never made")
    assert(got == nil and repo:head() == first, "the fast-forward did not fail at rename " .. tostring(skip))
    no_staged_name(root)
    -- f is gone or the whole new directory, never half of one.
    local fs = assert(Fs.status(root .. "/f"))
    if fs.exists and fs.is_dir then
      assert(Fs.read(root .. "/f/b.txt") == "b\n" and Fs.read(root .. "/f/c/d.txt") == "d\n")
    end
    -- Back to where it was, for the next case.
    assert(Fs.remove_tree(root .. "/f"))
    assert(Fs.remove_tree(root .. "/g"))
    assert(Fs.write(root .. "/a.txt", "text\n"))
    assert(Fs.write(root .. "/f", "file\n"))
    assert(Fs.write(root .. "/g", "gee\n"))
    matches(repo, root, first)
  end
  local got, why = repo:fast_forward(later, WHO)
  assert(got == later, tostring(why))
  matches(repo, root, later)
  no_staged_name(root)
end
