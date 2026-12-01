--- Which directory a tree verb runs in when it is started below the
--- project's root: `cosmic test` in `greet/` of a project already built
--- at its root is the root's, not a new tree of `greet/`'s own, whose
--- `require("greet")` finds nothing.
---
--- A tree is established where its build directory ([`build.paths`])
--- holds the projection, `cosmic.db`, and a working directory is in one
--- when that tree's last build also staged a source at or under it
--- (`build.db`'s `files`), or walked a file of the tool's own there (its
--- `tool`, which holds lang/check/init.tl). Nothing in the tree marks it: the climb asks
--- the resolver of each ancestor in turn. `build.db` alone is left by a
--- run that failed, in the wrong directory too, so it names no tree; and
--- a new project made below a built tree has staged nothing there, so it
--- stays a root of its own. The working directory whose build directory
--- holds a projection is the tree; else the nearest ancestor that holds
--- one and staged the working directory is, never the home directory or
--- anything above it; and where none does, the working directory is the
--- tree as before -- a first `cosmic test` starts a project where it is
--- run. `COSMIC_TREE=<dir>` names the root instead, `.` for the working
--- directory.
---
--- A word a `test` or `todos` line gives that names an existing path
--- is taken as that path, read from where the verb was started, and not
--- as a module name or search words.
---
--- `cosmic <file.tl>` (cmd.cosmic.dispatch's `run`) does not choose this way:
--- run in a subdirectory it builds that directory as a project, which
--- then makes it a root of its own.

local build_paths = require("build.paths")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local narrow = require("build.narrow")
local verb_list = require("cmd.cosmic.verb_list")

local record tree_root
  --- Where a verb was started and the tree it runs in instead.
  record Move
    --- The tree's root, absolute.
    root: string
    --- The command line, its path arguments read from where the verb
    --- was started and now relative to `root`.
    argv: {string}
  end

  --- What `move` decides.
  record Answer
    --- The move, or nil where the verb runs where it was started.
    move?: Move
    --- Why the command line is refused (`COSMIC_TREE` names no
    --- directory), or empty.
    refused: string
    --- Why a tree found was not used, or empty.
    note: string
  end
end

--- Whether a build wrote the projection of the project rooted at `dir`.
--- A directory with no build directory to have one in -- one the base
--- lies within, as an ancestor of COSMIC_BUILD_HOME does -- or whose
--- build directory cannot be named is no tree.
local function established(dir: string): boolean
  local directory, _ = build_paths.optional(dir)
  if directory == nil then return false end
  local found, _ = Fs.status(build_paths.under(directory).projection)
  return found ~= nil and found.exists
end

--- Whether `root`'s last build staged a source at `path` or under it,
--- `path` relative to `root`, or a file of the tool's own there (`tool`); nil and why when its `build.db` cannot be
--- read, which settles nothing either way.
-- TODO: climb from a directory the last build staged no Teal under --
-- prose alone (`doc/`, whose Markdown the walk skips), or one made
-- since -- which is now a root of its own: `cosmic fix` there fails
-- `../x.tl` as outside the project and builds it as one. The fix is
-- for the build to record the directories it walked, less the trees of
-- their own within it (`eval/`, [`build.identity.is_foreign_tree`]), and to climb
-- on that record.
local function staged(root: string, path: string): boolean?, string
  local file = build_paths.resolve(root).working
  local db, open_trouble = Sqlite.open(file)
  if db == nil then return nil, tostring(open_trouble) end
  local rows, trouble = db:rows("SELECT 1 FROM (SELECT path FROM files UNION ALL " ..
      "SELECT path FROM tool) WHERE path = ?1 OR " ..
      "substr(path, 1, length(?2)) = ?2 LIMIT 1", { { text = path }, { text = path .. "/" } })
  local _, _ = db:close()
  if rows == nil then return nil, file .. ": " .. tostring(trouble) end
  return #rows > 0, ""
end

--- The nearest ancestor of `dir`, absolute, that a build established and
--- staged `dir` in, or nil: none does, or `dir` is at or above `home`,
--- or `dir` holds an established tree itself. The climb ends at `home`
--- and at the filesystem root, neither of which is a tree. A second
--- result says why when a tree was found but its database could not be
--- read, so `dir` is left a root of its own for that reason.
--- @param dir an absolute directory
--- @param home the home directory, resolved, or nil for none
local function above(dir: string, home: string?): string?, string
  if established(dir) then return nil, "" end
  local here = dir
  while true do
    local parent = Fs.dirname(here)
    if parent == here or parent == "/" or parent == home then return nil, "" end
    if established(parent) then
      local rest, _ = Fs.relative(dir, parent)
      if rest == nil then return nil, "" end
      local found, trouble = staged(parent, rest)
      if found == nil then
        return nil, "not using the tree at " .. parent .. ": " .. trouble
      end
      if found then return parent, "" end
      return nil, ""
    end
    here = parent
  end
end

local paths <const> = verb_list.tree_paths

--- `word` read from the directory `from`, unnormalized.
local function joined_to(from: string, word: string): string
  if word:sub(1, 1) == "/" then return word end
  return (if from == "/" then "" else from end) .. "/" .. word
end

--- `word`, read from `from`, as a path from `root`: absolute where it is
--- not within it.
local function from_root(word: string, from: string, root: string): string
  local absolute = narrow.lexical(joined_to(from, word))
  local relative, _ = Fs.relative(absolute, root)
  return relative or absolute
end

--- The tree a command line's verb runs in and its command line for it,
--- or nil when it runs where it was started.
--- @param argv the command line, the verb at slot 1
--- @param options the verb's options, as [`cmd.cosmic.cli`] names them in `verbs`
--- @param home the home directory, or nil for none, where the climb ends
--- @param named `COSMIC_TREE`, or nil: the root, `.` for the working directory
function tree_root.move(argv: {string},
                        options: {string:boolean | Flags.Option}, home: string?,
                        named?: string): tree_root.Answer
  local verb = argv[1]
  if verb == nil then return { refused = "", note = "" } end
  local kind = paths[verb]
  if kind == nil then return { refused = "", note = "" } end
  local from, _ = Fs.absolute(".")
  if from == nil then return { refused = "", note = "" } end
  local root: string?
  local note = ""
  if named ~= nil and named ~= "" then
    root = narrow.lexical(joined_to(from, named))
    local directory_status, _ = Fs.status(root)
    local directory = directory_status ~= nil and directory_status.is_dir
    if directory ~= true then
      return { refused = "COSMIC_TREE=" .. named .. " is not a directory", note = "" }
    end
    local there, _ = Fs.absolute(root)
    if there == from then return { refused = "", note = "" } end
  else
    -- The home directory as `from` is spelled: resolved, else as given
    -- less its trailing slashes.
    local resolved: string? = nil
    if home ~= nil and home ~= "" then
      local real, _ = Fs.absolute(home)
      resolved = real or narrow.lexical(home)
    end
    root, note = above(from, resolved)
  end
  if root == nil then return { refused = "", note = note } end

  local rewrites: mut {integer: string} = {}
  local seen = 0
  local slot = 2
  local literal = false
  while argv[slot] ~= nil do
    local word = argv[slot]
    if not literal and word == "--" then
      literal = true
    elseif not literal and word:sub(1, 1) == "-" and word ~= "-" then
      local option = options[word]
      for _, entry in pairs(options) do
        if option == nil and entry is Flags.Option then
          for _, alias in ipairs(entry.aliases or {}) do
            if alias == word then option = entry end
          end
        end
      end
      if argv[1] == "todos" and word:sub(1, 10) == "--overlay=" and #word > 10 then
        -- The overlay folder is a path from where the command was run.
        rewrites[slot] = "--overlay=" .. from_root(word:sub(11), from, root)
      elseif option is Flags.Option and option.value ~= nil and word:find("=", 1, true) == nil then
        slot = slot + 1
        if argv[1] == "todos" and word == "--overlay" and argv[slot] ~= nil and argv[slot] ~= "" then
          rewrites[slot] = from_root(argv[slot], from, root)
        end
      end
    else
      seen = seen + 1
      local name = word
      if argv[1] == "test" then name = word:match("^(.-):[^:/]*$") or word end
      local takes = kind == "all" or (kind == "rest" and seen > 1)
      -- `todos`' first word names its command, which is no path.
      if not takes and kind == "named" and not (argv[1] == "todos" and seen == 1) then
        local there_status, _ = Fs.status(name)
        local there = there_status ~= nil and there_status.exists
        takes = there == true
      end
      if takes then
        local rewritten = from_root(name, from, root)
        rewrites[slot] = rewritten .. word:sub(#name + 1)
      end
    end
    slot = slot + 1
  end
  local line: mut {string} = {}
  for at, word in ipairs(argv) do
    line[#line + 1] = rewrites[at] or word
  end
  return { move = { root = root, argv = line }, refused = "", note = "" }
end

return tree_root
