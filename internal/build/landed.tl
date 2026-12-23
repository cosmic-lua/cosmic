--- What main's checks already passed: which files of cosmic's own tree hold what they held at the merge base of HEAD with
--- `origin/main`, and whether the code that checks them does too. A check that depends on some files and on its own code
--- alone, all of them as they were at the merge base, is taken to have passed in CI and is not run again. In a fresh
--- clone, where no memo ([`internal.build.check_memo`]) holds any verdict, that is the layout of nearly every Teal file
--- and the analysis of nearly all the C.
---
--- CI checks a file twice: before main moves to the commit that changed it (`cosmic check --changed`), and in the run of
--- `cosmic check .` on main itself. It speeds up a developer's run and is never what lands a change: in CI, and wherever
--- a run asks to check as CI does ([`Landed.at`]), there is no such base and everything is checked.
---
--- What a run here can pass over, main's own run or the change's CI finds. That is accepted, for three cases:
---
--- - a base whose own run on main has not ended, or failed: before main moves, a change to code that `--changed` does
---   not widen for ([`internal.build.fix`]'s `narrowed`) has not checked the other files with it
--- - a commit in the middle of a train, which was checked only with the commits after it
--- - an `origin/main` no CI has seen: a remote of another name, or a ref moved by hand
---
--- Of the core, only what it declares is compared, its C is not: a check that runs on another core with the same
--- declarations is taken for the same, as a memo takes it outside CI ([`check_memo.core_name`]).
local CeilingsBase = require("internal.build.ceilings_base")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local gen_syscalls = require("internal.build.gen_syscalls")
local type landed_base = require("internal.build.landed_base")
local Store = require("cosmic.store")
-- The compiler: held in the closure of whatever asks, as [`Landed.runs`] compares it.
local _ = require("internal.build.pipeline")

--- What decides which files a check covers and what is kept of it, beside the modules that make it.
local CHOICE <const>: {string} = { "internal/build/fix/init.tl", "internal/build/fix/laid.tl" }

--- What declares the globals. The core's bindings are each declared by a `.d.tl` file of `BINDINGS`, or derived from a
--- header ([`gen_syscalls.targets`]).
local GLOBALS <const>: {string} = { "lang/prelude.d.tl", "lang/stdlib.d.tl" }
local BINDINGS <const> = "internal/cosmic"

local class Landed is landed_base.Base
  root: string
  --- The commit HEAD grew from, on main.
  base: string
  source: CeilingsBase.Source
  --- The files of the base, by path from the root.
  listed: {string: boolean}
  --- Whether each path asked about holds the bytes it held at the base.
  mut known: mut {string: boolean}

  --- Which of `paths`, from the root, hold the bytes they held at the base: true for each that does.
  function same(self, paths: {string}): {string: boolean}
    local unknown: mut {string} = {}
    for _, path in ipairs(paths) do
      if self.known[path] == nil then unknown[#unknown + 1] = path end
    end
    if #unknown > 0 then
      local found = self.source:same(self.base, self.root, unknown)
      for _, path in ipairs(unknown) do
        self.known[path] = found[path] == true
      end
    end
    return self.known
  end

  --- Whether every one of `paths` holds the bytes it held at the base.
  function all(self, paths: {string}): boolean
    local found = self:same(paths)
    for _, path in ipairs(paths) do
      if found[path] ~= true then return false end
    end
    return true
  end

  --- Whether a check made by `modules` runs as it did at the base. Compared are the source of each, that of every module
  --- they load or name a type of ([`Store.closure`]), and that of the compiler, which writes their bytecode by those
  --- types. So are what the core declares and what chooses the files a check covers. A module `a.b` is `a/b.tl` or, where
  --- `a/b/` holds an `init.tl`, every Teal file in that directory, since such a module can be written in several of them;
  --- one that is neither is not known to be the same.
  function runs(self, modules: {string}): boolean
    local asked: mut {string} = { "internal.build.pipeline" }
    for _, name in ipairs(modules) do
      asked[#asked + 1] = name
    end
    local held, closure = pcall(Store.closure, asked, { types = true })
    if not held then return false end
    local paths: mut {string} = {}
    for _, group in ipairs({ CHOICE, GLOBALS }) do
      for _, path in ipairs(group) do
        paths[#paths + 1] = path
      end
    end
    for _, derived in ipairs(gen_syscalls.targets) do
      paths[#paths + 1] = derived.target.header
    end
    self:beside(paths, BINDINGS, ".d.tl")
    for _, name in ipairs(closure) do
      local stem = name:gsub("%.", "/")
      local before = #paths
      for _, path in ipairs({ stem .. ".tl", stem .. ".d.tl" }) do
        if self:there(path) then paths[#paths + 1] = path end
      end
      if self:there(stem .. "/init.tl") then
        self:beside(paths, stem, ".tl")
      end
      if #paths == before then return false end
    end
    return self:all(paths)
  end

  --- Adds to `paths` each file in the directory `dir`, of the tree or of the base, whose name ends in `ending`, but the
  --- tests.
  function beside(self, paths: mut {string}, dir: string, ending: string)
    local function add(path: string)
      if path:sub(-#ending) == ending and path:sub(-8) ~= "_test.tl" then
        paths[#paths + 1] = path
      end
    end
    local entries, _ = Fs.list(self.root .. "/" .. dir)
    for _, entry in ipairs(entries or {}) do
      add(dir .. "/" .. entry)
    end
    -- One taken out of the directory is only here.
    for path in pairs(self.listed) do
      if path:sub(1, #dir + 1) == dir .. "/" and path:find("/", #dir + 2, true) == nil then
        add(path)
      end
    end
  end

  --- Whether the tree still holds every file of the base whose path matches one of `patterns`, whatever it holds now.
  function keeps(self, patterns: {string}): boolean
    for path in pairs(self.listed) do
      for _, pattern in ipairs(patterns) do
        if path:find(pattern) ~= nil then
          local status, _ = Fs.status(self.root .. "/" .. path)
          if status == nil or not status.exists then return false end
        end
      end
    end
    return true
  end

  --- Whether the base or the tree holds the file `path`.
  function there(self, path: string): boolean
    if self.listed[path] == true then return true end
    local status, _ = Fs.status(self.root .. "/" .. path)
    return status ~= nil and status.exists
  end
end

--- The merge base of the tree at `root`, or nil where it has none that can be read, and where the run checks as CI does:
--- `GITHUB_ACTIONS` is `true`, or `COSMIC_CORE_SALT` is `bytes`, as [`check_memo.core_name`] reads them. `environment`
--- (the process's by default) and `source` are a test's to give. Nothing is fetched.
function Landed.at(root: string, environment?: {string: string}, source?: CeilingsBase.Source): Landed?
  local function get(name: Env.Name): string?
    if environment ~= nil then return environment[name] end
    return Env.read(name)
  end
  if get("GITHUB_ACTIONS") == "true" or get("COSMIC_CORE_SALT") == "bytes" then return nil end
  local from = source or CeilingsBase.live(root)
  if not from:checkout() then return nil end
  local base = from:merge_base("HEAD", "origin/main")
  if base == nil then return nil end
  local listed = from:paths(base)
  if listed == nil then return nil end
  return { root = root, base = base, source = from, listed = listed, known = {} }
end

return Landed
