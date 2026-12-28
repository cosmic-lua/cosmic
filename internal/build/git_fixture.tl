--- Git repositories for tests, created without a git program: a copy of the testdata repository, an empty repository,
--- and loose objects and commits written straight into a store for a tree without a worktree. Test support.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")

local record git_fixture
end

--- Writes `data` as a loose object of `kind` under `root`/.git and
--- returns its oid.
function git_fixture.loose(root: string, kind: string, data: string): string
  local whole = kind .. " " .. tostring(#data) .. "\0" .. data
  local oid = Codec.hex(Hash.digest("unsafe-sha1", whole))
  assert(Fs.mkdirs(root .. "/.git/objects/" .. oid:sub(1, 2)))
  assert(Fs.write(root .. "/.git/objects/" .. oid:sub(1, 2) .. "/" .. oid:sub(3), assert(Compress.encode("zlib", whole))))
  return oid
end

--- Writes a commit for a tree of `entries` (mode, name, oid), with `parent` if given, and returns its oid.
function git_fixture.loose_commit(root: string, entries: {{string}}, parent?: string): string
  local parts: mut {string} = {}
  for _, e in ipairs(entries) do
    parts[#parts + 1] = e[1]! .. " " .. e[2]! .. "\0" .. Codec.unhex(e[3]!)!
  end
  local tree = git_fixture.loose(root, "tree", table.concat(parts))
  local parents = if parent ~= nil then "parent " .. parent .. "\n" else "" end
  return git_fixture.loose(root, "commit", "tree " .. tree .. "\n" .. parents ..
      "author A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n")
end

--- Copies the repository testdata/git/scratch to `tmp`/`name` (default `"repo"`) and returns its path.
function git_fixture.scratch(tmp: string, name?: string): string
  local root = tmp .. "/" .. (name or "repo")
  assert(Fs.copy_tree("testdata/git/scratch", root))
  assert(Fs.rename(root .. "/dotgit", root .. "/.git"))
  return root
end

--- Creates an empty repository at `root`, as `git init` does.
function git_fixture.empty(root: string)
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" ..
      "[user]\n\tname = Test\n\temail = test@example.com\n"))
end

--- Writes `text` at `root`/`path`, making its directories.
function git_fixture.put(root: string, path: string, text: string)
  assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
  assert(Fs.write(root .. "/" .. path, text))
end

--- Returns the oid of the blob holding `text`.
function git_fixture.blob_oid(text: string): string
  return Codec.hex(Hash.digest("unsafe-sha1", "blob " .. tostring(#text) .. "\0" .. text))
end

return git_fixture
