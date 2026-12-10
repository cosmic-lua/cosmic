--- cosmic.git's checkout against I/O failures the checked core's fault
--- points make: a rename that fails as a full disk would, while the
--- writes are staged and after. Another core has no fault points, so
--- this module requires `checked`.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local Test = require("cosmic.test")
local testing = require("cosmic.internal.testing")

Test.policy{ requires = { "checked" } }

local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }

local function loose(root: string, kind: string, data: string): string
  local whole = kind .. " " .. tostring(#data) .. "\0" .. data
  local oid = Codec.hex(Hash.digest("unsafe-sha1", whole))
  assert(Fs.mkdirs(root .. "/.git/objects/" .. oid:sub(1, 2)))
  assert(Fs.write(root .. "/.git/objects/" .. oid:sub(1, 2) .. "/" .. oid:sub(3), assert(Compress.encode("zlib", whole))))
  return oid
end

local function loose_commit(root: string, entries: {{string}}, parent?: string): string
  local parts: mut {string} = {}
  for _, e in ipairs(entries) do
    parts[#parts + 1] = e[1]! .. " " .. e[2]! .. "\0" .. Codec.unhex(e[3]!)!
  end
  local tree = loose(root, "tree", table.concat(parts))
  local parents = if parent ~= nil then "parent " .. parent .. "\n" else "" end
  return loose(root, "commit", "tree " .. tree .. "\n" .. parents .. "author A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n")
end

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

--- A rename that fails while the writes are staged (each staged write
--- ends in one) changes nothing: what was staged before it, and the
--- directory made for d/e.txt, are taken out, a.txt keeps its text, the
--- removal never runs, and HEAD and the index stay.
local function test_a_failure_while_staging_changes_nothing(tmp: string)
  local repo, root, first, later = two_commits(tmp)
  for skip = 0, 2 do
    testing.fail_at("renameat", skip)
    local got, why = repo:fast_forward(later, WHO)
    assert(not testing.fail_at(), "staged write " .. tostring(skip) .. " never renamed")
    assert(got == nil, "the fast-forward did not fail at staged write " .. tostring(skip))
    assert(tostring(why):find("No space", 1, true) ~= nil or tostring(why):find("space", 1, true) ~= nil, tostring(why))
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
  -- Three staged writes, then the swap's second rename.
  testing.fail_at("renameat", 4)
  local got, _ = repo:fast_forward(later, WHO)
  assert(not testing.fail_at(), "the swap's second rename was never made")
  assert(got == nil)
  for _, path in ipairs(assert(Fs.walk(root, { skip = function(path: string): boolean
    return path == ".git"
  end }))) do
    assert(path:find(".cosmic-checkout-", 1, true) == nil, "a staged file stayed: " .. path)
  end
end
