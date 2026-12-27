--- Tests of [`internal.build.checkout`], over a repository each test writes.
local Checkout = require("internal.build.checkout")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Test = require("cosmic.test")

Test.policy{}

local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }

--- An empty repository at `root`.
local function repository(root: string): Git.Repo
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  return (assert(Git.open(root, { plain = true })))
end

--- The checkout tells a file it holds as the commit does by the blob's name: the same bytes are the same, an edit or a
--- line ending changed is not, and a file the commit lacks or the disk lacks is left out.
local function test_the_checkout_tells_the_files_it_holds_as_the_commit_does(tmp: string)
  local root = tmp .. "/repo"
  assert(Fs.mkdirs(root .. "/internal/build"))
  for _, name in ipairs({ "a", "b", "c", "gone" }) do
    assert(Fs.write(root .. "/internal/build/" .. name .. ".tl", "f() x()\n" .. name .. "()\n"))
  end
  local repo = repository(root)
  assert(repo:add({ "internal/build/a.tl", "internal/build/b.tl", "internal/build/c.tl", "internal/build/gone.tl" }))
  local commit = assert(repo:commit({ message = "base", author = WHO, committer = WHO }))
  assert(Fs.write(root .. "/internal/build/b.tl", "f() x()\nb() -- edited\n"))
  assert(Fs.write(root .. "/internal/build/c.tl", "f() x()\r\nc()\r\n"))
  assert(Fs.remove(root .. "/internal/build/gone.tl"))
  assert(Fs.write(root .. "/internal/build/new.tl", "new()\n"))
  local source = Checkout.live(root)
  assert(source:checkout() and not Checkout.live(tmp):checkout())
  assert(source:merge_base(commit, "HEAD") == commit and source:merge_base("HEAD", "origin/main") == nil)
  local listed = assert(source:paths(commit))
  assert(listed["internal/build/gone.tl"] == true and listed["internal/build/new.tl"] == nil)
  local same = source:same(commit, root, { "internal/build/a.tl", "internal/build/b.tl", "internal/build/c.tl", "internal/build/gone.tl", "internal/build/new.tl" })
  local found: mut {string} = {}
  for path in pairs(same) do
    found[#found + 1] = path
  end
  table.sort(found)
  assert(table.concat(found, " ") == "internal/build/a.tl", table.concat(found, " "))
end
