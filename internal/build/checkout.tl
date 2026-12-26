--- The git checkout a tree is, as the build asks of it: the commit it grew from, the files a commit holds and which of
--- them the tree still holds. Answered from the checkout's own files ([`cosmic.git`]); nothing is fetched.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")

local record Checkout
  --- What is asked of a checkout. [`Checkout.live`] answers from the files, a test from its own fields.
  interface Source
    --- Whether the tree is a git checkout.
    checkout: function(Source): boolean
    --- The commit that `a` and `b` (revisions) grew from, or nil where they share none or either cannot be read.
    merge_base: function(Source, a: string, b: string): string?
    --- Every file of the commit `base`, by path; nil where it cannot be read.
    paths: function(Source, base: string): {string: boolean}?
    --- Which of `paths` the tree at `root` holds as the commit `base` does, the same bytes, by path. A path it cannot tell
    --- of is left out.
    same: function(Source, base: string, root: string, paths: {string}): {string: boolean}
  end

  --- The [`Checkout.Source`] of the checkout at `root`.
  live: function(root: string): Source
end

local class Live is Checkout.Source
  root: string
  --- The checkout, opened when first asked.
  mut repo?: Git.Repo
  mut opened: boolean
  --- The files of the last commit asked about, with that commit.
  mut listing?: {string: Git.TreeEntry}
  mut listed?: string

  function listing_of(self, base: string): {string: Git.TreeEntry}?
    if self.listed == base then return self.listing end
    local repo = self:open()
    if repo == nil then return nil end
    local files, _ = repo:files(base)
    self.listing = files
    self.listed = if files == nil then nil else base end
    return files
  end

  function open(self): Git.Repo?
    if not self.opened then
      self.opened = true
      -- `plain`: no GIT_DIR or GIT_WORK_TREE of a hook may name another repository.
      local repo, _ = Git.open(self.root, { plain = true })
      self.repo = repo
    end
    return self.repo
  end

  function checkout(self): boolean
    return self:open() ~= nil
  end

  function merge_base(self, a: string, b: string): string?
    local repo = self:open()
    if repo == nil then return nil end
    local found, _ = repo:merge_base(a, b)
    if found == nil or found == false then return nil end
    return found
  end

  function paths(self, base: string): {string: boolean}?
    local files = self:listing_of(base)
    if files == nil then return nil end
    local out: mut {string: boolean} = {}
    -- Files only: no link and no submodule.
    for path, entry in pairs(files) do
      if entry.mode == "100644" or entry.mode == "100755" then out[path] = true end
    end
    return out
  end

  function same(self, base: string, root: string, paths: {string}): {string: boolean}
    local out: mut {string: boolean} = {}
    local files = self:listing_of(base)
    if files == nil then return out end
    for _, path in ipairs(paths) do
      local entry = files[path]
      local there, _ = Fs.read(root .. "/" .. path)
      if entry ~= nil and there ~= nil then
        -- The blob's name is the hash of its header and bytes, SHA-1 or SHA-256 by the repository's format.
        local object = "blob " .. tostring(#there) .. "\0" .. there
        local digest: string? = nil
        if #entry.oid == 40 then
          local named, _ = Hash.sha1dc(object)
          digest = named
        elseif #entry.oid == 64 then
          digest = Hash.sha256(object)
        end
        if digest ~= nil and Codec.hex(digest) == entry.oid:lower() then out[path] = true end
      end
    end
    return out
  end
end

function Checkout.live(root: string): Checkout.Source
  local source: Live = { root = root, repo = nil, opened = false, listing = nil, listed = nil }
  return source
end

return Checkout
