--- Git checkout queries used by the build: the commit a tree grew from, the files in a commit, and which of those
--- files the tree still holds. Reads only from the checkout's own files ([`cosmic.git`]); nothing is fetched.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")

local record Checkout
  --- Checkout queries. [`Checkout.live`] reads from the checkout's files; a test supplies its own fields.
  interface Source
    --- Returns true if the tree is a git checkout.
    checkout: function(Source): boolean
    --- Returns the commit that revisions `a` and `b` grew from, or nil if they share no common commit or either
    --- cannot be read.
    merge_base: function(Source, a: string, b: string): string?
    --- Returns the set of file paths in commit `base`, or nil if `base` cannot be read.
    paths: function(Source, base: string): {string: boolean}?
    --- Returns the subset of `paths` whose bytes in the tree at `root` match commit `base`. Any path that cannot be
    --- checked is omitted.
    same: function(Source, base: string, root: string, paths: {string}): {string: boolean}
  end

  --- Returns a [`Checkout.Source`] for the checkout at `root`.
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
      -- `plain` prevents a hook's GIT_DIR or GIT_WORK_TREE from naming another repository.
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
