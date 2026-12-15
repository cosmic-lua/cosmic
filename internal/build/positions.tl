--- Position is the manifest: whether a file can be reached from outside
--- its own directory is a question of where it sits, not of its name.
---
--- A directory's own `init.tl` is the one path outside code may import,
--- the ordinary way Lua already resolves `require("a.b")` to
--- `a/b/init.tl`, and every other file directly inside that directory
--- is a sibling, reachable only from a file that itself sits inside it.
--- A nested directory with no `init.tl` has no entry, so only a member that says `--- @public` is reached. The root
--- and a top-level directory with no `init.tl` are namespaces instead:
--- each file directly in one is a flat module of its own, public by
--- construction, as [`cosmic/fs.tl`] is. See [`positions.check`].
---
--- The module shape comes from [`internal.build.module`]; this check is a
--- whole-plan gate, outside the identity of a cached compile.

local Fs = require("cosmic.fs")
local AnalysisSchema = require("internal.build.analysis_schema")
local type module = require("internal.build.module")
local type tree = require("internal.build.tree")

local record positions
  type Module = module.Plan

  --- One module's breach of the position rules, as [`positions.violations`] gives it.
  record Violation
    --- The module that requires what it may not.
    module: module.Plan
    --- What [`positions.check`] says of it, beginning with the module's file.
    message: string
  end

  --- Who may require a module, as [`positions.reach`] gives it when not every importer may.
  record Reach
    --- The directory a module must sit under to require it, with no `/` at its end.
    within: string
    --- Whether an `internal` directory scopes it (to `within`, the parent of that directory), and not a closed one.
    internal: boolean
    --- The `internal` directory itself, for an internal module, as `a/internal`; "" for a closed one.
    through: string
  end

  --- What the running binary says of the standard library's modules, as a check of a project's tree asks it.
  record Library
    --- The modules it records as public ([`internal.build.schema`]'s `public_modules`), each set.
    public: {string: boolean}
    --- The modules of the library's namespace that a database of it carries and leaves out of the public ones it
    --- records, each set: those a closed directory keeps.
    kept: {string: boolean}
  end
end

--- The file's own name, with no directory in front of it.
local function basename(file: string): string
  return file:match("([^/]+)$") or file
end

--- The directory a file sits in, or "" when it sits at the tree's root.
local function dirname(file: string): string
  return file:match("^(.*)/[^/]+$") or ""
end

--- The directory `file`'s module is a member of: the one it sits in, or,
--- for a directory's own `init.tl`, the one that directory sits in --
--- `a/b/init.tl` is the module `a.b`, a member of `a/`.
local function home_of(file: string): string
  local dir = dirname(file)
  if file == dir .. "/init.tl" or file == dir .. "/init.tmpl" then
    return dirname(dir)
  end
  return dir
end

--- Where an `internal` directory scopes a file to: the directory `parent` that holds the `internal` component ("" for the
--- root), and the directory `through` that component.
local record Scope
  parent: string
  through: string
end

--- The directory that scopes `file` by the Go rule: the parent `X` of the last `internal` directory component of its
--- path, and the directory through that component. `a/b/internal/c.tl` is internal to `a/b`; `internal/c.tl` to the
--- root, which is "". Nil for a file with no such component.
local function internal_scope(file: string): Scope?
  local parts: mut {string} = {}
  for part in dirname(file):gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  for at = #parts, 1, -1 do
    if parts[at] == "internal" then
      return { parent = table.concat(parts, "/", 1, at - 1), through = table.concat(parts, "/", 1, at) }
    end
  end
  return nil
end

--- Whether a module of the test kind, or test support ([`analysis_schema.is_support`]): what only a test may require.
local function is_test_side(m: positions.Module): boolean
  return m.kind == "test" or AnalysisSchema.is_support(m.file)
end

--- The directories of the library in cosmic's own tree: the standard library and the language. A module of the library
--- (not a test or test support) requires only modules of the library, so that it never requires the tool, a program or
--- anything else the binary carries above it. The tool sits in `internal/build/`, which a root `internal/` leaves open to
--- the whole tree: this layering, not the directory, keeps the library from requiring it.
local LIBRARY: {string} = { "cosmic", "lang" }

--- Whether `file` sits in the library ([`LIBRARY`]).
local function in_library(file: string): boolean
  for _, dir in ipairs(LIBRARY) do
    if Fs.within(file, dir) then
      return true
    end
  end
  return false
end

--- Whether every require in `modules` respects position, and if not,
--- each that breaks a rule and why, one a line. Two rules hold in every project.
---
--- **A closed directory.** A module's home directory ([`home_of`]) is open
--- to every importer when it is the root, or a top-level directory with no
--- `init.tl` of its own: a namespace of flat modules, as `cosmic/` and
--- `internal/build/` are. Any other directory is closed, and only a file inside
--- it may import a member of it. A directory's own `init.tl` is a member
--- of the directory around it, so it is the one path into a closed
--- directory from outside; a nested directory without one has no entry,
--- so only a member opened as below is reached from outside it. A module whose opening doc block holds the line `--- @public`
--- ([`internal.build.analysis_schema`]'s `public_tag`) is open to every importer, wherever it sits outside an `internal`
--- directory: the line opens a closed directory's module, never an internal one.
---
--- **An `internal` directory.** A module whose path has an `internal` directory component, `X/internal/...`, may be
--- required only by modules under `X/` (the project's root for a top-level `internal/`), as Go has it,
--- `X/internal/init.tl` included: the internal package itself is internal to its parent. Below `X/internal/` the
--- closed-directory rule holds as if that directory were a root: a file directly in it or in a directory of it with no
--- `init.tl` is internal to `X/`, and a member of a closed directory deeper down is private to that directory.
---
--- Three more hold in cosmic's own tree alone (`standing.own`). A test and test support (a file of the top-level
--- `test/` directory) may be required only by a test or test support, since the tool carries neither
--- ([`internal.build.work`]'s `is_tool`) and a test the tool carried for a module requiring it could change under that module
--- unseen; a project's program may require a test, its binary being built from its tree whole. A module of the library
--- ([`LIBRARY`]: the standard library and the language) requires only the library, so that it never requires the tool.
--- And one place does not fit the directory rule and is a stated exception: the standard library's `cosmic/internal/` is
--- internal to the tree root, not to `cosmic/` (the tool and its tests are the library's implementation too).
---
--- `cosmic.internal.*` is the standard library's shared machinery that users do not see: a project tree's module
--- requiring one is refused, one of the tree's own, or a Teal module the running binary carries (`carried`). A raw table
--- has neither, and its `.d.tl` is the reserved namespace's to guard.
---
--- The standard library's closed directories keep their own as a project's do: a project tree's module requiring a
--- module the running binary carries and keeps out of the public ones it records (`library`) is refused, and told the
--- public module above it to require in its place.
--- A file checked alone (`cosmic --standalone <file>`, `cosmic -e`) runs no position check, and is told the same of such a
--- require by [`internal.build.project_refusals`], in the same words ([`positions.kept`]).
---
--- Declarations (`.d.tl`) never reach this check: `collect` leaves
--- them out, and `cosmic/internal/`'s are guarded by the reserved
--- `cosmic.internal.` namespace, which no ordinary `require` satisfies.
--- @param modules every module the tree holds, with its requires
--- @param standing what the tree is to the running tool: cosmic's own tree may define `cosmic.*` and holds what that
---   reserves
--- @param carried whether the running binary carries a row of a module,
---   which tells a project tree's Teal `cosmic.internal.*` from a raw table
--- @param library what the running binary records of the library's modules; nil where it records nothing, and no
---   module of the library is then refused as private
function positions.check(modules: {positions.Module}, standing: tree.Standing,
                         carried?: function(name: string): boolean, library?: positions.Library): boolean, string
  local found = positions.violations(modules, standing, carried, library)
  if #found == 0 then
    return true, ""
  end
  local lines: mut {string} = {}
  for _, one in ipairs(found) do
    lines[#lines + 1] = one.message
  end
  return false, table.concat(lines, "\n")
end

--- Each directory that holds an `init.tl` (or an `init.tmpl`) among `files`, the files of a tree's modules, with that
--- entry's file: what [`positions.reach`] takes to tell a closed directory from a namespace.
function positions.entries(files: {string}): {string: string}
  local entries: mut {string: string} = {}
  for _, file in ipairs(files) do
    if basename(file) == "init.tl" or basename(file) == "init.tmpl" then
      entries[dirname(file)] = file
    end
  end
  return entries
end

--- Who may require the module of `file` by the two rules of [`positions.check`] that hold in every project: nil when
--- every importer may, else the directory a module must sit under to require it. `entries` are the tree's, as
--- [`positions.entries`] gives them. `public` says whether the module says `--- @public`, and is asked only of a module
--- of a closed directory, since reading its source costs. `own` is whether the tree is cosmic's own, whose
--- `cosmic/internal/` is internal to the root. The rules of cosmic's own tree alone (the library's layer, a test and test
--- support) are not this one's.
function positions.reach(file: string, entries: {string: string}, public: function(): boolean,
                         own: boolean): positions.Reach?
  local internal = internal_scope(file)
  if internal ~= nil then
    -- Below its `internal` directory a file is judged by the closed-directory rule as if that directory were a root:
    -- `X/internal/a.tl` and a namespace `X/internal/ns/b.tl` are internal to `X`, while a member of a closed
    -- directory below them, `X/internal/ns/dir/c.tl`, stays private to that directory.
    local home = home_of(file)
    local prefix = internal.through .. "/"
    local below = if home:sub(1, #prefix) == prefix then home:sub(#prefix + 1) else "" end
    if below ~= "" and (below:find("/", 1, true) ~= nil or entries[home] ~= nil) and not public() then
      return { within = home, internal = false, through = "" }
    end
    -- cosmic's own tree: the library's `cosmic/internal/` is internal to the root, not to `cosmic/`.
    --
    -- TODO: move `cosmic/internal/` to `internal/` at the root and delete this exception, which the Go rule
    -- as it stands then gives for nothing. It waits on the name `internal` being free of the projects that
    -- have a module of that name, since the library's would take it (`cosmic.internal.*` becomes
    -- `internal.*`), and on the reserved `cosmic.internal.` namespace moving with it. [`internal.build.docs`]'s `closed_in`
    -- leans on the same exception (it passes `own` as true, a `cosmic/internal/` module being always the library's):
    -- delete its comment with it.
    if internal.parent == "" or (own and internal.through == "cosmic/internal") then
      return nil
    end
    return { within = internal.parent, internal = true, through = internal.through }
  end
  local home = home_of(file)
  if home == "" or (not home:find("/", 1, true) and entries[home] == nil) or public() then
    return nil
  end
  return { within = home, internal = false, through = "" }
end

--- What a refusal of the library's private module `name` says to require in its place, ending in "or ": the nearest
--- module above it that `public` holds ([`cosmic.web`] for `cosmic.web.router`); "" where none above it is public.
local function instead(name: string, public: {string: boolean}): string
  local above = name:match("^(.*)%.[^.]+$")
  while above ~= nil do
    if public[above] == true then
      return "require " .. above .. " in its place, or "
    end
    above = above:match("^(.*)%.[^.]+$")
  end
  return ""
end

--- What is said of a project's require of the module `name` that `library` keeps: that it is private to its directory,
--- and what to require in its place. Nil where the binary records nothing (`library` is nil) or does not keep it.
function positions.kept(name: string, library: positions.Library?): string?
  if library == nil or library.kept[name] ~= true or library.public[name] == true then
    return nil
  end
  return name .. " is private to its directory in the standard library, and a project may not require it: " ..
    instead(name, library.public) .. "ask that the module say `--- @public`"
end

--- Every breach [`positions.check`] would name, one per `require` that breaks a rule, in module order and then
--- in the order of the requires: what a caller that refuses the modules rather than the tree reads. `modules`,
--- `standing`, `carried` and `library` are as `check` takes them.
function positions.violations(modules: {positions.Module}, standing: tree.Standing,
                              carried?: function(name: string): boolean,
                              library?: positions.Library): {positions.Violation}
  local found: mut {positions.Violation} = {}
  local by_path: mut {string:positions.Module} = {}
  local files: mut {string} = {}
  for _, m in ipairs(modules) do
    by_path[m.path] = m
    files[#files + 1] = m.file
  end
  local entries = positions.entries(files)

  --- The breach of `m` requiring `name`, or nil.
  local function judge(m: positions.Module, name: string): string?
    local other = by_path[name]
    if name:sub(1, 16) == "cosmic.internal." and not standing.own and
        (other ~= nil or (carried ~= nil and carried(name))) then
      return m.file .. ": " .. name .. " is internal to cosmic's own tree; " ..
        "`cosmic.internal.*` is the standard library's, and a project may not require it"
    end
    if other == nil and not standing.own then
      local kept = positions.kept(name, library)
      if kept ~= nil then
        return m.file .. ": " .. kept
      end
    end
    if other ~= nil then
      local reach = positions.reach(other.file, entries, function(): boolean
        return AnalysisSchema.declares_public(other.source)
      end, standing.own)
      if reach ~= nil and not Fs.within(m.file, reach.within) then
        if reach.internal then
          return m.file .. ": " .. name .. " is internal to " .. reach.within .. "/ (it sits in " .. reach.through ..
            "/); only a module under " .. reach.within .. "/ may require it: move " .. m.file .. " under " ..
            reach.within .. "/, or " .. other.file .. " out of internal/"
        end
        local home_entry = entries[reach.within]
        local entry = if home_entry ~= nil then ("its entry is " .. home_entry) else
          (reach.within .. "/ has no init.tl entry") end
        return m.file .. ": " .. name .. " is private to " .. reach.within ..
          "/; only a file inside it may import it (" .. entry .. "), or the module can say `--- @public`"
      end
      if standing.own and is_test_side(other) and not is_test_side(m) then
        return m.file .. ": " .. name .. " is a test or test support; only a test or test " ..
          "support may import one, since the tool carries none"
      end
      if standing.own and in_library(m.file) and not is_test_side(m) and not in_library(other.file) then
        return m.file .. ": " .. name .. " is outside the library (" .. table.concat(LIBRARY, "/, ") ..
          "/); in cosmic's own tree a module of the library requires only the library, which sits below the tool " ..
          "and everything else: drop the require, or move " .. m.file .. " out of the library"
      end
    end
    return nil
  end
  for _, m in ipairs(modules) do
    for _, name in ipairs(m.requires) do
      local message = judge(m, name)
      if message ~= nil then
        found[#found + 1] = { module = m, message = message }
      end
    end
  end
  return found
end

--- Whether the file `file`, a module of `kind`, may require the module `name` that `modules` holds, by the rules of
--- [`positions.check`], so that a hint names nothing the next check refuses. `modules` are the modules of the tree with no
--- requires of their own.
function positions.permits(modules: {positions.Module}, file: string, kind: string, name: string,
                           standing: tree.Standing, carried?: function(name: string): boolean,
                           library?: positions.Library): boolean
  local asked: mut {positions.Module} = {}
  for _, m in ipairs(modules) do
    if m.file ~= file then asked[#asked + 1] = m end
  end
  asked[#asked + 1] = { path = "", file = file, kind = kind, source = "", source_hash = "", requires = { name },
    tests = {}, inputs = nil }
  local fine, _ = positions.check(asked, standing, carried, library)
  return fine
end

return positions
