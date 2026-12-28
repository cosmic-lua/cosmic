--- Tracks what main's checks have already passed: which files in cosmic's tree still match the merge base of HEAD and
--- `origin/main`, and whether the checking code also matches. If a check depends only on files and on its own code,
--- and all of them match the merge base, the check is assumed to have passed in CI and is skipped. In a fresh clone,
--- where no memo ([`internal.build.check_memo`]) holds any verdict, this skips the layout check of nearly every Teal
--- file and the analysis of nearly all the C files.
---
--- CI checks a file twice: before main moves to the commit that changed it (`cosmic check --changed`), and in the
--- `cosmic check .` run on main itself. Skipping these checks speeds up a developer's run and is never what lands a
--- change. In CI, and whenever a run asks to check as CI does ([`Landed.at`]), there is no such base and everything
--- is checked.
---
--- Anything a local run skips is still caught by main's own run or by the change's CI. That trade-off is accepted for
--- three cases:
---
--- - a base whose own run on main failed or has not finished: before main moves, a change to code that `--changed`
---   does not widen for ([`internal.build.fix`]'s `narrowed`) has not checked the other files with it
--- - a commit in the middle of a train, which was checked only together with the commits after it
--- - an `origin/main` that no CI has seen, such as a remote with another name or a ref moved by hand
---
--- Only the core's declarations are compared, not its C code. A check that runs on another core with the same
--- declarations counts as the same, the way a memo treats it outside CI ([`check_memo.core_name`]).
local Checkout = require("internal.build.checkout")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local gen_syscalls = require("internal.build.gen_syscalls")
local type landed_base = require("internal.build.landed_base")
local Store = require("cosmic.store")
-- Keeps the compiler in the closure of any caller, because [`Landed.runs`] compares it.
local _ = require("internal.build.pipeline")

--- Files that decide which files a check covers and what is kept of it, in addition to the modules that make up the
--- check.
local CHOICE <const>: {string} = { "internal/build/fix/init.tl", "internal/build/fix/laid.tl" }

--- Files that declare the globals. Each core binding is declared by a `.d.tl` file in `BINDINGS` or derived from a
--- header ([`gen_syscalls.targets`]).
local GLOBALS <const>: {string} = { "lang/prelude.d.tl", "lang/stdlib.d.tl" }
local BINDINGS <const> = "internal/cosmic"

local class Landed is landed_base.Base
  root: string
  --- The commit HEAD grew from, on main.
  base: string
  source: Checkout.Source
  --- The files of the base, by path from the root.
  listed: {string: boolean}
  --- Whether each queried path still holds the same bytes as in the base.
  mut known: mut {string: boolean}

  --- Returns which of `paths` (relative to the root) hold the same bytes as in the base, mapping each matching path
  --- to true.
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

  --- Returns true if every path in `paths` holds the same bytes as in the base.
  function all(self, paths: {string}): boolean
    local found = self:same(paths)
    for _, path in ipairs(paths) do
      if found[path] ~= true then return false end
    end
    return true
  end

  --- Returns true if a check made by `modules` runs the same as at the base. It compares the source of each module in
  --- `modules`, every module they load or name a type from ([`Store.closure`]), and the compiler, which writes their
  --- bytecode using those types. It also compares the core's declarations and the files that choose which files a
  --- check covers. A module `a.b` maps to `a/b.tl`, or to every Teal file in `a/b/` if that directory holds an
  --- `init.tl`, because such a module can span several files. A module that is neither is not known to be the same.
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

  --- Adds to `paths` each file in `dir` (from the tree or the base) whose name ends with `ending`, except test files.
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
    -- Files removed from the directory appear only in `self.listed`.
    for path in pairs(self.listed) do
      if path:sub(1, #dir + 1) == dir .. "/" and path:find("/", #dir + 2, true) == nil then
        add(path)
      end
    end
  end

  --- Returns true if the tree still has every file from the base whose path matches any of `patterns`, regardless of
  --- its current contents.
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

  --- Returns true if the base or the tree holds the file `path`.
  function there(self, path: string): boolean
    if self.listed[path] == true then return true end
    local status, _ = Fs.status(self.root .. "/" .. path)
    return status ~= nil and status.exists
  end
end

--- Returns the merge base of the tree at `root`, or nil if none can be read or if the run checks as CI does
--- (`GITHUB_ACTIONS` is `true`, or `COSMIC_CORE_SALT` is `bytes`, as [`check_memo.core_name`] reads them).
--- `environment` defaults to the process environment; tests may pass `environment` and `source`. Nothing is fetched.
function Landed.at(root: string, environment?: {string: string}, source?: Checkout.Source): Landed?
  local function get(name: Env.Name): string?
    if environment ~= nil then return environment[name] end
    return Env.read(name)
  end
  if get("GITHUB_ACTIONS") == "true" or get("COSMIC_CORE_SALT") == "bytes" then return nil end
  local from = source or Checkout.live(root)
  if not from:checkout() then return nil end
  local base = from:merge_base("HEAD", "origin/main")
  if base == nil then return nil end
  local listed = from:paths(base)
  if listed == nil then return nil end
  return { root = root, base = base, source = from, listed = listed, known = {} }
end

return Landed
