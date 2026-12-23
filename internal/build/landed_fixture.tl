--- A tree with a merge base that answers from fields, for the tests of what main's checks passed ([`internal.build.landed`]).
local type CeilingsBase = require("internal.build.ceilings_base")
local Fs = require("cosmic.fs")
local gen_syscalls = require("internal.build.gen_syscalls")
local Landed = require("internal.build.landed")
local Store = require("cosmic.store")
-- A test's store holds a module with its bytecode only where something loads it, and the code of the checks names only a
-- type of some: these are them, and the importer, which loads the rest.
local _ = require("cosmic.tailscale.node")
local _ = require("internal.build.importer")
local _ = require("internal.build.landed_base")
local _ = require("internal.build.module")

--- A checkout whose base holds `files`, by path.
local class LandedFixture is CeilingsBase.Source
  mut base?: string
  mut files: mut {string: string}
  --- Whether it says of every path that the tree holds what the base does, whatever either holds.
  mut agrees: boolean
  --- How many times it was asked anything.
  mut asked: integer

  function checkout(self): boolean
    self.asked = self.asked + 1
    return true
  end
  function merge_base(self, _a: string, _b: string): string? return self.base end
  function has(self, _base: string): boolean return true end
  function fetch(self, _base: string): string? return "nothing is fetched" end
  function shallow(self): boolean return false end
  function ancestor(self, _base: string): boolean return true end
  function paths(self, _base: string): {string: boolean}?
    local out: mut {string: boolean} = {}
    for path in pairs(self.files) do
      out[path] = true
    end
    return out
  end
  function blobs(self, _base: string, _paths: {string}): {string: string}? return nil end
  function same(self, _base: string, root: string, paths: {string}): {string: boolean}
    local out: mut {string: boolean} = {}
    for _, path in ipairs(paths) do
      local there, _ = Fs.read(root .. "/" .. path)
      if self.agrees or (there ~= nil and there == self.files[path]) then out[path] = true end
    end
    return out
  end

  --- Writes `text` to the file `path` of the tree at `root`, and to the base.
  function hold(self, root: string, path: string, text: string)
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
    assert(Fs.write(root .. "/" .. path, text))
    self.files[path] = text
  end

  --- Holds a file for each module of the closure of `modules` and of the compiler, and the rest [`Landed`] compares, so
  --- that their code is what it was at the base.
  function hold_code(self, root: string, modules: {string})
    self:hold(root, "lang/prelude.d.tl", "-- the globals\n")
    self:hold(root, "lang/stdlib.d.tl", "-- the globals\n")
    self:hold(root, "internal/build/fix/init.tl", "-- the choice of the files\n")
    self:hold(root, "internal/build/fix/laid.tl", "-- what is kept\n")
    self:hold(root, "internal/cosmic/text.d.tl", "-- a binding\n")
    for _, derived in ipairs(gen_syscalls.targets) do
      self:hold(root, derived.target.header, "")
    end
    local asked: mut {string} = { "internal.build.pipeline" }
    for _, name in ipairs(modules) do
      asked[#asked + 1] = name
    end
    for _, name in ipairs(Store.closure(asked, { types = true })) do
      self:hold(root, (name:gsub("%.", "/")) .. ".tl", "-- " .. name .. "\n")
    end
  end

  --- What main's checks passed of the tree at `root`, in the environment `environment` (by default none).
  function landed(self, root: string, environment?: {string: string}): Landed?
    return Landed.at(root, environment or {}, self)
  end
end

local record made
  --- A base that holds nothing yet.
  new: function(): LandedFixture
end

function made.new(): LandedFixture
  return { base = "0123456789abcdef0123456789abcdef01234567", files = {}, agrees = false, asked = 0 }
end

return made
