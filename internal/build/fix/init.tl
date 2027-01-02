--- `cosmic fix`: check a tree's Teal, C, YAML, Markdown and Zig files, and write back what can be fixed
--- automatically.
---
--- It reads each Teal file as written with the checker's parser ([`lang.syntax_node`]) and checks three things:
--- - the file parses
--- - its links resolve ([`internal.build.syntax_links`])
--- - no function duplicates one in the standard library ([`internal.build.fix.near`], read from its doc comments by
---   [`internal.build.syntax_analyzer`])
---
--- It formats Teal files with [`internal.build.fix.format`]. If the formatter refuses a file (because of a syntax
--- error, a layout that does not match the file, or a layout that is not a fixed point), `cosmic fix` leaves the file
--- untouched and reports the reason. If every syntax error in a file has a respelling fix ([`Parser.Repair`]),
--- `cosmic fix` writes those fixes.
---
--- You can pass paths to narrow the run; by default it checks the whole tree in the working directory. It writes back
--- formatted Teal, links rewritten from plain code spans, formatted C, and formatted flow-style YAML. `cosmic check`
--- writes nothing and reports what `cosmic fix` would change, which is what a gate runs. It fails on any Teal file
--- that is not formatted or that the formatter refuses.
---
--- A second run changes nothing the first did not. CI's format-check step runs `cosmic check .` over the whole tree.
---
--- A run over all of cosmic's own tree (or with `--changed`) also checks `internal/ci/`, the CI driver, on the pinned
--- release it runs on, from a copy staged as CI runs it, in addition to its own checks
--- ([`internal.build.fix.pinned_ci`]).
---
--- It also formats flow-style YAML ([`internal.build.flow`]): any explicitly named YAML file and, in cosmic's own
--- tree, the workflows and actions under `.github/` when a named directory covers them. A block-style YAML file is
--- refused if named directly and skipped otherwise. An unreadable file ends the run.
---
--- In cosmic's own tree, it also checks C files. Every C file is formatted according to `internal.build.c`. Every
--- `.c` file is then compiled to its syntax tree and checked against the rules in `internal.build.c`; a finding
--- refuses the file and must be fixed by hand. Headers are checked through the files that include them.
---
--- When checking every Teal source in cosmic's own tree (`cosmic check .`, as CI runs it), it also builds the tree's
--- projection with the checker. It then runs the whole-tree checks ([`internal.build.tree_checks`]) and verifies that
--- every public example and user-guide example compiles as shown, on its own ([`internal.build.example_checks`]). If
--- the tree does not build, the run fails because these checks need its projection. A note on the standard library
--- also fails the run instead of remaining a note. When given specific paths in cosmic's own tree, it runs only the
--- fast subset of these checks (taking only seconds): doc references, public and rendered docs for the named Teal
--- files, and doc searches. It also reports any markers in a file that may hold none
--- ([`internal.build.marked_files`]).
---
--- `--changed` lists the paths that changed since the whole tree passed
--- (`cosmic check --changed $(git diff --name-only main)`). It checks only those paths, yet reports as a whole-tree
--- run would, running every cross-file check over the whole tree ([`fix.narrowed`]). If a named path is part of what
--- checks each file alone (the C rules, the readers of Teal), it covers the whole tree and says why. A branch's CI
--- runs `--changed` in place of the whole-tree check; main's push still runs the whole-tree check.
---
--- In any project, it also checks that links in comments and Markdown resolve ([`internal.build.links`]): each Teal
--- and C file it covers, and each Markdown and Zig file (whose layout it never changes). A plain code span that would
--- link to one thing is turned into a link ([`internal.build.links`]'s `rewrite`), and a Markdown file's definitions
--- are rewritten to match. `cosmic check` is the dry run and fails on any span it would link. A path ignored by the
--- tree's own `.gitignore` files ([`internal.build.fix.ignored`]), and anything under a `node_modules/`, is not
--- covered, and no link names it. If git cannot say (no git, no repository), only `node_modules/` is ignored.

local build_paths = require("internal.build.paths")
local check_memo = require("internal.build.check_memo")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local identity = require("internal.build.identity")
local type c_check = require("internal.build.c")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local Clock = require("cosmic.clock")
local clock = require("internal.build.clock")
local PinnedCi = require("internal.build.fix.pinned_ci")
local docs = require("internal.build.docs")
local refusals = require("internal.build.refusals")
local Diff = require("cosmic.diff")
local Doc = require("cosmic.doc")
local flow = require("internal.build.flow")
local laid = require("internal.build.fix.laid")
local type Landed = require("internal.build.landed")
local FixRead = require("internal.build.fix.read")
local ReadMemo = require("internal.build.fix.read_memo")
local ReadFan = require("internal.build.fix.read_fan")
local MemoFan = require("internal.build.memo_fan")
local FixRewrites = require("internal.build.fix.rewrites")
local Put = require("internal.build.fix.put")
local Rewrite = require("lang.rewrite")
local Format = require("internal.build.fix.format")
local link_files = require("internal.build.link_files")
local link_resolve = require("internal.build.link_resolve")
local links = require("internal.build.links")
local near = require("internal.build.fix.near")
local ignored = require("internal.build.fix.ignored")
local Ast = require("lang.ast")
local ErrorRender = require("lang.error_render")
local Findings = require("internal.build.findings")
local SourceParse = require("lang.source_parse")
local Declarations = require("lang.declarations")
local SyntaxLinks = require("internal.build.syntax_links")
local SyntaxNode = require("lang.syntax_node")
local reboot = require("internal.build.reboot")
local rebuild = require("internal.build.rebuild")
local Alone = require("lang.alone")
local template = require("cosmic.template")
local tree = require("internal.build.tree")
local tree_checks = require("internal.build.tree_checks")
local Ceilings = require("lang.ceilings")
local Verdict = require("internal.build.fix.verdict")
local Proc = require("cosmic.proc")
local MarkedFiles = require("internal.build.marked_files")
local Markers = require("lang.markers")
local Env = require("cosmic.env")
local Sqlite = require("cosmic.sqlite")
local TerminalText = require("cosmic.terminal_text")

local logger = require("internal.build.logger")
local progress = require("internal.build.progress")
local log = logger.log
local plural = require("lang.plural")
local voice = require("internal.build.fix_voice")

--- The notices reported so far. Each `line` comes from [`ignored.of`] and names the root, so a repository is reported
--- once no matter which layer asked. Another repository (a language server holds several) is reported separately.
local told_ignored: mut {string: boolean} = {}

--- Prints `line` unless it was already printed.
local function ignored_notice(line: string)
  if told_ignored[line] == true then return end
  told_ignored[line] = true
  voice.say(line)
end

local record fix
  --- Arguments for a run, as parsed from the command line by its verb.
  record Asked
    --- The full command line with the verb at slot 1. A stale tool runs it again once it is rebuilt.
    argv: {string}
    --- The files and directories named, none of them empty.
    paths: {string}
    --- True if only files that changed since the whole tree passed are laid out (`--changed`).
    changed: boolean
    --- The `Old=new` of `--rename`.
    rename?: string
  end

  --- Runs `cosmic check` on what `asked` holds and returns its exit status ([`cmd/cosmic/check.tl`] registers it).
  check: function(asked: fix.Asked): integer
  --- Runs `cosmic fix` on what `asked` holds and returns its exit status ([`cmd/cosmic/fix.tl`] registers it).
  run: function(asked: fix.Asked): integer
  --- Exposes [`internal.build.fix.format`]'s `format` as [`format_text`] for callers outside `internal/build/fix/`,
  --- such as the language server's formatting ([`internal.build.lsp.session`]).
  format_text: function(source: string, name: string): Format.Result
  --- Lays out the Teal file `file` (holding `source`) on its own. Leaves the file unchanged if the formatter refuses
  --- it, if it cannot be written, or if it is a link or a static asset.
  format_file: function(file: string, source: string)
  --- Returns true if `line`, a note from [`fix.notes`] in the tree at `root`, fails the run. In cosmic's own tree
  --- (`own`), a note on the standard library fails the run regardless of which paths are covered, because the
  --- whole-tree check fails on it. Any other note is reported and passes.
  note_fails: function(root: string, line: string, own: boolean): boolean

  --- Inputs to [`fix.read_teal`]: the run's root, its Teal files, the chosen files, whether the run only checks, and
  --- whether the tree is cosmic's own.
  record TealGiven
    root: string
    files: {string}
    picked: Chosen
    checking: boolean
    own: boolean
    --- True if the run failed before the Teal step. When true, memos do not drop unused entries, because a failing
    --- run keeps what a later run may still ask for.
    failed: boolean
    --- Returns what main's checks passed ([`Landed.at`]), called during a run over all of cosmic's own tree. When
    --- nil, nothing is queried.
    landed?: function(): Landed?
  end

  --- What [`fix.read_teal`] found.
  record TealRead
    --- Reasons why files could not be read, parsed or laid out.
    failures: {string}
    --- The files it wrote, or would write.
    changed: {string}
    --- Each fix of a syntax error it wrote, or would write.
    rewrote: {string}
    --- The files not laid out, and what laying each out changes, as a unified diff ([`fix.layout_diff`]).
    unlaid: {string}
    unlaid_diff: {string: string}
    --- Link facts for files not stored in the read memo. Link checking reads the other files from the memo using
    --- `read_salt`, which is nil if the memo holds none.
    facts: {string: links.Facts}
    read_salt?: string
    ready: mut {string: {near.Candidate}}
    --- Number of files parsed. Zero when every file in the tree is held by both the read memo and the layout memo.
    parsed: integer
  end

  --- Returns the tree-check findings ([`tree_checks.named`]) for `named` (mapping each file to its path under `root`)
  --- in a partial run over cosmic's own tree. If `mends` is true, stale markers are removed and not reported: each
  --- written file is listed in `edited`, and each file that could not be written is listed in `failures`.
  named_checks: function(root: string, standing: tree.Standing, named: {string: string}, mends: boolean,
    fresh: boolean, edited: mut {string}, failures: mut {string}): {string}

  --- Reads and lays out the Teal files of a run, writing each file that changes unless checking only. A whole-tree
  --- run stores what it read from each already-laid-out file in the read memo, so the next run parses only files
  --- whose text changed and files that fail to parse.
  read_teal: function(given: TealGiven): TealRead
  --- Storage for per-file verdicts from [`fix.links`]. When a file's text has not changed and its links get the same
  --- answers, checking resolves none of them ([`link_resolve.answer`]). Holds the lookup and store functions for the
  --- memo ([`internal.build.check_memo`], kind `links`) and the salt for its keys.
  record LinkMemo
    get: function(key: string): string?
    put: function(key: string, value: string)
    salt: string
  end

  --- Returns a [`LinkMemo`] backed by the check memo `db`, using `salt` for its keys.
  link_memo_in: function(db: Sqlite.Handle, salt: string): LinkMemo

  --- What [`fix.links`] found: each link that does not resolve, notes on what it could not check, each plain span
  --- that would be linked ([`internal.build.links`]'s `rewrite`), and each file it linked spans in.
  record Linked
    broken: {string}
    notes: {string}
    would: {string}
    --- Each Markdown file whose block of definitions would change.
    redefined: {string}
    rewritten: {string}
  end

  --- Outcome of laying out a Teal file ([`fix.lay_out_source`]):
  ---
  --- - `laid`: already laid out.
  --- - `unlaid`: not laid out, and a check wrote nothing.
  --- - `written`: laid out and written.
  --- - `refused`: refused by the formatter or by parsing its layout; nothing was written.
  --- - `unwritten`: could not be written ([`internal.build.fix.put`]).
  enum LaidState
    "laid"
    "unlaid"
    "written"
    "refused"
    "unwritten"
  end

  --- Result of laying out a Teal file.
  record Laid
    state: LaidState
    --- What the file holds now, and its parse.
    text: string
    chunk: Ast.Chunk
    --- Reason for failure in states that wrote nothing and produced no layout (all except `laid`, `unlaid` and
    --- `written`).
    why: string
    --- For `unlaid`, the layout the file would have.
    would?: string
  end

  --- Context for resolving link names, and a function to close what it opened.
  record LinkSource
    context: link_resolve.Context
    close: function()
    --- Reason the build triggered to resolve a link failed, once a build fails. Links then resolve against the last
    --- build, and the run fails.
    mut unbuilt?: string
  end

  --- The files one invocation covers, and the named paths it refuses: paths that do not exist, and paths that are not
  --- sources the verb handles. A refused path is carried here rather than ending the verb, so it is reported and
  --- counted like any other refused file and the run still ends with the verb's summary.
  record Chosen
    files: {string}
    --- The C files, checked only in cosmic's own tree.
    c_files: {string}
    --- The YAML files in flow style, laid out by [`internal.build.flow`].
    flow_files: {string}
    --- The Markdown and Zig files, whose links are checked and which
    --- are never rewritten.
    checked: {string}
    refused: {string}
    --- True if a path named on the command line cannot be read. The run then cannot do what was asked and exits 5.
    missing?: boolean
    --- The templates (`.tmpl`), which are parsed and never rewritten:
    --- a template has no layout.
    templates: {string}
    --- True if `files` covers every Teal source in cosmic's own tree, as `cosmic check .` does. Only then does the
    --- run apply [`internal.build.tree_checks`]. A `--changed` run is whole too ([`fix.narrowed`]).
    whole: boolean
    --- Named Teal files (also in `files`) that are not inputs of the project at the root
    --- ([`internal.build.identity`]'s `is_input`: under `bin/`, `vendor/`, a hidden directory, or outside the root).
    --- The build never reads them, so [`fix.chosen`] sets them apart for standalone checking, as
    --- `cosmic --standalone` does. In cosmic's own tree, only files outside the tree are included. Nil if there are
    --- none.
    alone?: {string}
    --- For a `--changed` run, everything a whole-tree run covers. Cross-file checks (build-refused asserts and links)
    --- still run over these files. Nil for any other run.
    every?: Chosen
    --- For a `--changed` run, the Teal files whose notes it reads ([`fix.notes`]), when they differ from `files`.
    noted?: {string}
    --- For a `--changed` run that widens to lay out the whole tree, the reason: a named path is part of what checks
    --- each file alone.
    widened?: string
    --- For a `--changed` run that lays out every C file and only the other named files, the reason: a named path is
    --- part of what checks C files alone ([`fix.narrowed`]).
    c_widened?: string
  end
end

--- Paths never fixed: the build output, upstream sources and their patch records, the C core, the shell script that
--- fetches zig, a project's static assets (and a program's own under `cmd/<name>/static/`: [`skip`]), and anything
--- hidden.
local not_source: {string:boolean} = {
  ["o"] = true,
  ["static"] = true,
  ["vendor"] = true,
  ["patch"] = true,
  ["bin"] = true,
  ["core"] = true,
}

--- Returns a canonical name for the Teal file `path`: its directory is made absolute while its own filename is kept,
--- so a link stays itself instead of resolving to what it points at.
local function named_as(path: string): string
  local parent, _ = Fs.absolute(Fs.dirname(path))
  if parent == nil then return path end
  return parent .. "/" .. Fs.basename(path)
end

--- Returns true if `path` lies in a checkout of cosmic, meaning an ancestor directory holds `core/` and
--- [`internal/build/importer.tl`].
local function in_a_checkout(path: string): boolean
  local dir = Fs.dirname(path)
  while true do
    local core, _ = Fs.status(dir .. "/core")
    local importer, _ = Fs.status(dir .. "/internal/build/importer.tl")
    if core ~= nil and core.is_dir and importer ~= nil and importer.exists then return true end
    local parent = Fs.dirname(dir)
    if parent == dir then return false end
    dir = parent
  end
end

--- Returns true if the Teal file `path` in a project at `root` is checked alone because it is not an input of that
--- project's build: it lies outside `root`, under a directory [`identity.is_input`] rejects, or under a hidden
--- directory. The path is judged as named ([`named_as`]): a link inside the build pointing to a file under `bin/`
--- belongs to the build, which reads it.
local function checked_alone(root: string, own: boolean, path: string): boolean
  -- TODO: once `fix` can check a file in cosmic's own tree that is not an input to it (`eval/`, which is a project of
  -- its own, and `lang/*.d.tl`) in the project that reads it, run the rest of this check (hidden, `is_input`) on
  -- cosmic's own tree too.
  local top, _ = Fs.absolute(root)
  if top == nil then return false end
  local relative, _ = Fs.relative(named_as(path), top)
  -- Outside the root (which [`Fs.relative`] reports by returning nil and a Failure), a file is checked alone rather
  -- than only laid out, even in cosmic's own tree. The exception is a file in another checkout of cosmic, whose
  -- modules a check alone cannot see.
  if relative == nil or relative == ".." or relative:sub(1, 3) == "../" then
    return not own or not in_a_checkout(named_as(path))
  end
  if own then return false end
  for part in relative:gmatch("[^/]+") do
    if part:sub(1, 1) == "." then return true end
  end
  return not identity.is_input(relative, false)
end

--- The fixture of forms that the grammar refuses on purpose (a project written in them is refused in the checker's
--- words, [`internal.build.project_grammar_tool_test`]). These files are never read.
local refused_on_purpose <const>: string = "testdata/projects/removed_forms"

local function skip(entry: string): boolean
  local first = entry:match("^([^/]+)") or entry
  if not_source[first] == true or entry:match("^cmd/[^/]+/static$") ~= nil or entry:match("^cmd/[^/]+/static/") ~= nil then
    return true
  end
  if entry == refused_on_purpose or String.starts_with(entry, refused_on_purpose .. "/") then
    return true
  end
  return Fs.basename(entry):sub(1, 1) == "."
end

--- Returns every file under `root` whose name ends in `extension` (`.tl` by default), as paths relative to `root`.
--- Declaration files are included among the `.tl` files. Their links and notes are read like any other source's.
--- Returns nil and an error message if the tree cannot be read.
local function sources(root: string, extension?: string): {string}?, string
  local files, trouble = Fs.walk(root, { skip = skip })
  if files == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if String.ends_with(file, extension or ".tl") then
      out[#out + 1] = file
    end
  end
  return out, ""
end

--- Returns every template under `root`, as paths relative to `root`, except those under a `testdata/` directory. The
--- build never makes a module of templates under `testdata/` ([`internal.build.derivation`]), and a test may keep
--- them broken on purpose.
local function template_sources(root: string): {string}?, string
  local files, trouble = sources(root, ".tmpl")
  if files == nil then return nil, trouble end
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if file:sub(1, 9) ~= "testdata/" and file:find("/testdata/", 1, true) == nil then
      out[#out + 1] = file
    end
  end
  return out, ""
end

--- Returns true if `path` is a file whose links are checked and nothing more.
local function check_only(path: string): boolean
  return String.ends_with(path, ".md") or String.ends_with(path, ".zig")
end

--- Returns every file under `root` whose links are checked and that is not laid out, as paths relative to `root`.
--- This includes each Markdown and Zig file that [`link_files.walk`] finds, and the core's Teal files, which a
--- narrower run names like any other file. The core's C is checked separately.
local function checked_sources(root: string): {string}?, string
  local files, trouble = link_files.walk(root)
  if files == nil then
    return nil, trouble
  end
  local out: mut {string} = {}
  local left_alone = ignored.of(root, ignored_notice)
  for _, file in ipairs(files) do
    local core_teal = file:sub(1, 5) == "core/" and
      (String.ends_with(file, ".tl") or String.ends_with(file, ".lua"))
    if (check_only(file) or core_teal) and not left_alone(file) then out[#out + 1] = file end
  end
  return out, ""
end

--- Returns true if `files`, however each was named, contains every Teal source under `root`.
local function covers(root: string, files: {string}): boolean
  local all, _ = sources(root)
  if all == nil then return false end
  local named: mut {string: boolean} = {}
  for _, file in ipairs(files) do
    local absolute, _ = Fs.absolute(file)
    if absolute ~= nil then named[absolute] = true end
  end
  for _, file in ipairs(all) do
    local absolute, _ = Fs.absolute(root .. "/" .. file)
    if absolute == nil or named[absolute] ~= true then return false end
  end
  return true
end

--- Returns true if `file` is named as YAML.
local function is_yaml(file: string): boolean
  return String.ends_with(file, ".yml") or String.ends_with(file, ".yaml")
end

--- Returns the flow-style YAML files that `dir` covers, as paths relative to `dir`. For the tree's root, these are
--- the files under its `.github/`. For that `.github/` or a directory under it, they are the files under `dir`. For
--- any other directory, none are returned, because the tree walk skips `.github/` anywhere else. A file that cannot
--- be read is a failure, not skipped.
local function workflow_sources(dir: string, root: string): {string}?, string
  dir = dir:gsub("/+$", "")
  if dir == "" then dir = "/" end
  local absolute, _ = Fs.absolute(dir)
  local top, _ = Fs.absolute(root)
  local inside: string? = nil
  if absolute ~= nil and top ~= nil then
    local relative, _ = Fs.relative(absolute, top)
    if relative ~= nil and relative ~= ".." and relative:sub(1, 3) ~= "../" then
      inside = relative
    end
  end
  if inside == nil then
    return {}, ""
  end
  local within = inside == ".github" or inside:sub(1, 8) == ".github/"
  if not within and inside ~= "." then
    return {}, ""
  end
  local base = if within then dir else dir .. "/.github" end
  local prefix = if within then "" else ".github/" end
  local st, _ = Fs.stat(base)
  if st == nil or st.kind ~= "dir" then
    return {}, ""
  end
  local files, trouble = Fs.walk(base, { skip = function(entry: string): boolean
    return Fs.basename(entry):sub(1, 1) == "."
  end })
  if files == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if is_yaml(file) then
      local text, read_trouble = Fs.read(base .. "/" .. file)
      if text == nil then
        return nil, tostring(read_trouble)
      end
      if flow.is_flow(text) then
        out[#out + 1] = prefix .. file
      end
    end
  end
  table.sort(out)
  return out, ""
end

--- Returns the files that one invocation covers: the named `paths`, or the whole tree under `root` when no path is
--- named.
---
--- One stat call checks what a named path is first. A path that does not exist is reported missing rather than judged
--- by its suffix, which would report `nosuchdir/` with a remark about Teal. A directory is walked for its Teal
--- sources (and, in cosmic's own tree, C and flow-style YAML). A named file is judged by its suffix, so a file that
--- is none of those types is refused here instead of being sent to the parser to fail with a syntax error.
---
--- Only a failure to walk a directory fails outright. Any other path that the verb does not accept is recorded as a
--- refusal among the named paths. `root` is the tree to cover when no path is named. `paths` are the paths named on
--- the command line. `standing` is what `root` is to the running tool ([`tree.standing`]).
function fix.chosen(root: string, paths: {string}, standing: tree.Standing): fix.Chosen?, string
  local own = standing.own
  if #paths == 0 then
    local all, trouble = sources(root)
    if all == nil then
      return nil, trouble
    end
    local checked, checked_trouble = checked_sources(root)
    if checked == nil then
      return nil, checked_trouble
    end
    local found_templates, templates_trouble = template_sources(root)
    if found_templates == nil then
      return nil, templates_trouble
    end
    local templates: {string} = found_templates
    local c_files: {string} = {}
    local flow_files: {string} = {}
    if own then
      local found, c_trouble = require("internal.build.c").sources(root)
      if found == nil then
        return nil, c_trouble
      end
      c_files = found
      local workflows, flow_trouble = workflow_sources(root, root)
      if workflows == nil then
        return nil, flow_trouble
      end
      flow_files = workflows
    end
    return { files = all, c_files = c_files, flow_files = flow_files, checked = checked,
      templates = templates, refused = {}, whole = own }, ""
  end
  local out: mut {string} = {}
  local c_out: mut {string} = {}
  local flow_out: mut {string} = {}
  local checked_out: mut {string} = {}
  local templates_out: mut {string} = {}
  local refused: mut {string} = {}
  local absent = false
  local alone_out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local real_root, _ = Fs.absolute(root)
  --- Returns true if the real path `real` is a static directory of the project or under one: `static/`, or a
  --- program's own `cmd/<name>/static/` ([`identity.is_static`]).
  local function under_static(real: string): boolean
    if real_root == nil or real:sub(1, #real_root + 1) ~= real_root .. "/" then return false end
    local relative = real:sub(#real_root + 2)
    return relative == "static" or relative:match("^cmd/[^/]+/static$") ~= nil or identity.is_static(relative)
  end
  for _, path in ipairs(paths) do
    local what, missing = Fs.stat(path)
    local real: string? = nil
    if what ~= nil then
      local resolved, _ = Fs.absolute(path)
      real = resolved
    end
    if what == nil then
      refused[#refused + 1] = tostring(missing)
      absent = true
    elseif real ~= nil and under_static(real) then
      refused[#refused + 1] = path .. ": a static asset, which is carried verbatim, not laid out"
    elseif what.kind == "dir" then
      local under, trouble = sources(path)
      if under == nil then
        return nil, trouble
      end
      for _, file in ipairs(under) do
        local named = path .. "/" .. file
        if seen[named_as(named)] == nil then
          seen[named_as(named)] = true
          out[#out + 1] = named
          if checked_alone(root, own, named) then alone_out[#alone_out + 1] = named end
        end
      end
      local checked, checked_trouble = checked_sources(path)
      if checked == nil then
        return nil, checked_trouble
      end
      for _, file in ipairs(checked) do
        checked_out[#checked_out + 1] = path .. "/" .. file
      end
      local templates, templates_trouble = template_sources(path)
      if templates == nil then
        return nil, templates_trouble
      end
      for _, file in ipairs(templates) do
        templates_out[#templates_out + 1] = path .. "/" .. file
      end
      if own then
        local c_under, c_trouble = require("internal.build.c").sources(path)
        if c_under == nil then
          return nil, c_trouble
        end
        for _, file in ipairs(c_under) do
          c_out[#c_out + 1] = path .. "/" .. file
        end
        local workflows, flow_trouble = workflow_sources(path, root)
        if workflows == nil then
          return nil, flow_trouble
        end
        local base = path:gsub("/+$", "")
        for _, file in ipairs(workflows) do
          flow_out[#flow_out + 1] = base .. "/" .. file
        end
      end
    elseif String.ends_with(path, ".c") or String.ends_with(path, ".h") then
      if own then
        c_out[#c_out + 1] = path
      else
        refused[#refused + 1] = path .. ": C is checked only in cosmic's own tree"
      end
    elseif is_yaml(path) then
      flow_out[#flow_out + 1] = path
    elseif check_only(path) then
      checked_out[#checked_out + 1] = path
    elseif String.ends_with(path, ".tmpl") then
      templates_out[#templates_out + 1] = path
    elseif not String.ends_with(path, ".tl") then
      refused[#refused + 1] = path .. ": not a Teal, C or template source, YAML, Markdown or Zig"
    else
      if seen[named_as(path)] == nil then
        seen[named_as(path)] = true
        out[#out + 1] = path
        if checked_alone(root, own, path) then alone_out[#alone_out + 1] = path end
      end
    end
  end
  return { files = out, c_files = c_out, flow_files = flow_out, checked = checked_out,
    templates = templates_out, refused = refused, missing = absent, whole = own and covers(root, out), alone = alone_out }, ""
end

--- Modules whose code checks each file alone, together with every module they require short of `file_check_runners`.
--- This covers reading Teal ([`lang.syntax_node`], [`internal.build.syntax_links`],
--- [`internal.build.syntax_analyzer`]), notes on the standard library ([`internal.build.fix.near`]), YAML layout
--- ([`internal.build.flow`]), C layout and rules ([`internal.build.c`]), and what prints the summary and identifies
--- cosmic's own tree ([`internal.build.tree`]), whose files a full run covers. A change to one of these modules can
--- change what a run reports for an unchanged file, so a `--changed` run naming one covers the whole tree
--- ([`fix.narrowed`]). Modules that check the tree as a whole (the build, the tree checks, and the links) are not
--- listed here. A `--changed` run already performs those checks over the whole tree.
local file_checks: {string} = { "lang.syntax_node", "internal.build.syntax_links", "internal.build.syntax_analyzer", "internal.build.flow", "internal.build.c",
  "internal.build.fix.near", "internal.build.fix.laid", "internal.build.logger", "internal.build.tree",
  "internal.build.fix_voice", "cosmic.template" }

--- `file_checks` except the C rules ([`internal.build.c`]). A module must be reached from one of these to affect
--- checks on files other than C files. A change to a module reached only from the C rules checks every C file against
--- those rules and does not lay out any other unchanged file ([`fix.narrowed`]).
local other_checks: mut {string} = {}
for _, module in ipairs(file_checks) do
  if module ~= "internal.build.c" then other_checks[#other_checks + 1] = module end
end

--- Modules where the closure of `file_checks` stops: each only runs a program for a check. [`cosmic.child`] runs
--- clang, zig and the bootstrap for [`internal.build.c`] and [`internal/build/zig.tl`], whose binaries are pinned in
--- bin/ and internal/ci/cosmic-driver.pin. Including [`cosmic.child`] in the closure would pull in the sandbox, the
--- network and the tailnet, causing a change to any of them to lay out the whole tree. Only the C rules read what
--- [`cosmic.child`] runs, and a `--changed` run checks every C file against them only when one changes. A change to
--- [`cosmic.child`] that alters clang's output is caught by internal/build/c's tests, by the next run that checks the
--- C files, or by the weekly run over the whole tree. Any module that a check also requires through another path
--- stays in the closure.
local file_check_runners: {string} = { "cosmic.child" }

--- Top-level directories that cause a `--changed` run to cover the whole tree, mapped to the reason: files that the
--- program or the clang reading each C file is built from or runs on. Tests in these directories (`core/*_test.tl`)
--- are excluded.
local file_check_dirs: {string: string} = {
  ["vendor"] = "the program is built from vendor/",
  ["patch"] = "the program is built from patch/'s records",
  ["bin"] = "bin/ pins zig, whose clang reads each C file",
  ["core"] = "the program runs on core/, whose headers each C file reads",
  ["cmd"] = "the program starts in cmd/",
}

--- Returns true if `path` (among the paths covered by `file_check_dirs` and `file_check_files`) affects only C file
--- checks: core/'s headers (which each C file reads and the program's own C compiles), the zig whose clang reads each
--- C file and the script that fetches it, or the cosmic that the C rules run clang through. Any other path in core/
--- or bin/ is part of the program that lays out every file.
local function c_check_path(path: string): boolean
  if path == "bin/zig" or path == "bin/zig.pin" or path == "internal/ci/cosmic-driver.pin" then
    return true
  end
  return path:match("^core/[^/]+%.h$") ~= nil
end

--- Like `file_check_dirs`, but keyed by a file's full path: this verb, what builds and writes the program (the image
--- that [`identity.record_fingerprint`] names, minus the directories above), and the pin of the cosmic that the C
--- rules run clang through ([`internal.build.c`] passes it to the compiler to read).
local file_check_files: {string: string} = {
  ["internal/build/fix/init.tl"] = "this verb checks each file",
  ["build.zig"] = "the program is built by build.zig",
  ["build.zig.zon"] = "the program is built by build.zig",
  ["internal/build/vendor_libs.zig"] = "the program's vendored libraries are built by internal/build/vendor_libs.zig",
  ["internal/build/wasm.zig"] = "the program's core for wasm is built by internal/build/wasm.zig",
  ["internal/build/aws_lc.zig"] = "the program's vendored libraries are built by internal/build/vendor_libs.zig",
  ["internal/build/launcher.tl"] = "the program is written by internal/build/launcher.tl",
  ["internal/build/artifact.tl"] = "the program is written by internal/build/artifact.tl",
  ["internal/cosmic/artifact_layout.tl"] = "the program is written by internal/cosmic/artifact_layout.tl",
  ["internal/build/patch.tl"] = "the program's vendored libraries are patched by internal/build/patch.tl",
  ["internal/ci/cosmic-driver.pin"] = "the C rules run clang through the cosmic it pins",
}

--- Returns `path` relative to `root` without a leading `./` or trailing `/`, or "" for `root` itself. Returns nil if
--- `path` is outside `root`.
local function under(root: string, path: string): string?
  local out = path
  if String.starts_with(out, root .. "/") then
    out = out:sub(#root + 2)
  elseif out == root then
    out = ""
  elseif out:sub(1, 1) == "/" then
    return nil
  end
  while out:sub(1, 2) == "./" do out = out:sub(3) end
  out = out:gsub("/+$", "")
  if out == "." then out = "" end
  if out == ".." or out:sub(1, 3) == "../" then return nil end
  return out
end

--- Returns true if `file`, a path under the root, is `named` or under `named`.
local function inside(file: string, named: string): boolean
  return named == "" or file == named or String.starts_with(file, named .. "/")
end

--- Returns the files under the root for the modules listed in `checks` and every module they require, short of
--- `file_check_runners`, as recorded in the running program's `databases` ([`Store.databases()`]). Returns nil and an
--- error message if `databases` holds no record for any of those modules.
local function file_check_sources(databases: {Sqlite.Handle}, checks: {string}): {string: boolean}?, string
  local roots: mut {string} = {}
  for _, module in ipairs(checks) do
    roots[#roots + 1] = "('" .. module .. "')"
  end
  local runners: mut {string} = {}
  for _, module in ipairs(file_check_runners) do
    runners[#runners + 1] = "'" .. module .. "'"
  end
  local query = "WITH RECURSIVE closure(module) AS (VALUES " .. table.concat(roots, ", ") ..
    " UNION SELECT imports.requires FROM imports JOIN closure ON imports.path = closure.module" ..
    " WHERE imports.requires NOT IN (" .. table.concat(runners, ", ") .. ")) " ..
    "SELECT modules.path, modules.file FROM closure JOIN modules ON modules.path = closure.module"
  local out: mut {string: boolean} = {}
  local found: mut {string: boolean} = {}
  for _, db in ipairs(databases) do
    local rows, _ = db:rows(query)
    for _, row in ipairs(rows or {}) do
      found[row:text(1)] = true
      out[row:text(2)] = true
    end
  end
  for _, module in ipairs(checks) do
    if found[module] ~= true then
      return nil, module .. " is not among the program's modules"
    end
  end
  return out, ""
end

--- Returns the files that a `--changed` run lays out. `every` is the full tree ([`fix.chosen`] with no path named).
--- `changed` lists the paths (files under `root` or directories holding them) that changed since a full run passed.
--- Every C file is checked against its rules when any C file changed, because a rule reads other files. The run is
--- whole and performs every cross-file check over `every`: the tree checks, the asserts the build refuses, the links,
--- and notes on the standard library, which read the docs of all of it. A named path that was removed lays out
--- nothing.
---
--- If a named path is part of what checks each file alone (`file_checks`, read from `databases`, and the like), an
--- unchanged file can be judged differently, so this returns `every` with `widened` set to the reason. It does the
--- same for a path outside `root`. If every such path is part of what checks C files alone ([`c_check_path`], and
--- modules required only by [`internal.build.c`]), it lays out every C file and only the other named files, with
--- `c_widened` set to the reason. `databases` is the program's own ([`Store.databases()`]), which lists its modules'
--- requires.
function fix.narrowed(root: string, every: fix.Chosen, changed: {string},
                      databases: {Sqlite.Handle}): fix.Chosen
  local function widened(why: string): fix.Chosen
    return { files = every.files, c_files = every.c_files, flow_files = every.flow_files,
      checked = every.checked, templates = every.templates, refused = every.refused, missing = every.missing,
      whole = every.whole,
      every = every, widened = why }
  end
  local named: mut {string} = {}
  for _, path in ipairs(changed) do
    local relative = under(root, path)
    if relative == nil then return widened(path .. ": outside the tree") end
    if relative == "" then return widened(path .. ": the whole tree") end
    named[#named + 1] = relative
  end
  local checking, checking_trouble = file_check_sources(databases, file_checks)
  if checking == nil then return widened(checking_trouble) end
  local others, others_trouble = file_check_sources(databases, other_checks)
  if others == nil then return widened(others_trouble) end
  -- Returns why `path` is part of what checks each file alone (or nil if it is not), and whether it affects only C
  -- file checks.
  local function reason_of(path: string): string?, boolean
    local first = path:match("^([^/]+)") or path
    local why: string? = nil
    local c_only = true
    if not String.ends_with(path, "_test.tl") then
      local dir = file_check_dirs[first]
      if dir ~= nil then
        why = dir
        c_only = c_check_path(path)
      end
    end
    for file, reason in pairs(file_check_files) do
      if inside(file, path) then
        why = why or reason
        c_only = c_only and c_check_path(file)
      end
    end
    for file in pairs(checking) do
      if inside(file, path) then
        why = why or "it checks each file alone"
        c_only = c_only and others[file] ~= true
      end
    end
    return why, c_only
  end
  local c_widened: string? = nil
  for _, path in ipairs(named) do
    local why, c_only = reason_of(path)
    if why ~= nil then
      if not c_only then return widened(path .. ": " .. why) end
      c_widened = c_widened or (path .. ": " .. why)
    end
  end
  local function picked(files: {string}): {string}
    local out: mut {string} = {}
    for _, file in ipairs(files) do
      local relative = under(root, file) or file
      for _, path in ipairs(named) do
        if inside(relative, path) then
          out[#out + 1] = file
          break
        end
      end
    end
    return out
  end
  local files = picked(every.files)
  local c_files: {string} = {}
  if c_widened ~= nil or #picked(every.c_files) > 0 then c_files = every.c_files end
  -- A note on the standard library fails the run and reads the docs that the program carries for every standard
  -- library file. Those docs can change when either a standard library file or the code that writes them changes.
  local noted: mut {string} = {}
  for _, file in ipairs(every.files) do
    if tree_checks.standard(under(root, file) or file) then noted[#noted + 1] = file end
  end
  for _, file in ipairs(files) do
    if not tree_checks.standard(under(root, file) or file) then noted[#noted + 1] = file end
  end
  return { files = files, c_files = c_files, flow_files = picked(every.flow_files),
    checked = {}, templates = picked(every.templates), refused = {},
    whole = every.whole, every = every, noted = noted, c_widened = c_widened }
end

--- Lays out each YAML file in `files` ([`internal.build.flow`]), writing it back unless `checking` is true. Each file
--- that changes (or would change) is appended to `changed`. Each refused file (not in flow style, or not accepted by
--- [`flow.format`]) is appended to `failures` with the reason.
function fix.lay_out(files: {string}, checking: boolean, changed: mut {string}, failures: mut {string})
  for _, file in ipairs(files) do
    local source, read_trouble = Fs.read(file)
    local out, flow_trouble: string?, string
    if source == nil then
      flow_trouble = tostring(read_trouble)
    elseif not flow.is_flow(source) then
      flow_trouble = "not in flow style: only a YAML file whose value opens with { or [ is laid out"
    else
      out, flow_trouble = flow.format(source)
    end
    if out == nil then
      failures[#failures + 1] = file .. ": " .. flow_trouble
    elseif out ~= source then
      local why = if checking or source == nil then "" else Put.over(file, source, out) end
      if why == "" then
        changed[#changed + 1] = file
      else
        failures[#failures + 1] = why
      end
    end
  end
end

--- Returns the new text of `file`, a file of `kind` with its spans linked, as it is written. Returns nil and an error
--- message if linking changes the layout of C. Linking changes only comment text, which Teal layout never reads, so a
--- laid-out Teal file stays laid out ([`internal/build/fix/grammar_tool_test.tl`] checks this).
local function relaid(kind: string, linked: string): string?, string
  if kind == "c" then
    local out, trouble = require("internal.build.c").laid_out(linked)
    if out == nil then return nil, trouble end
    if out ~= linked then return nil, "linking its spans changes its layout" end
  end
  return linked, ""
end

--- Returns a lookup function for the files in `root` by name, matching [`Context.named_files`]. It includes every
--- file that a link may name, excluding `o/` at the root, any `.git`, and paths that `left_alone` marks as ignored
--- (their directories are not walked). The tree is walked once, on the first call. Only a path that names no file
--- queries it.
local function named_files(root: string, left_alone: function(string): boolean): function(string): {string}
  local by_name: mut {string: mut {string}} = {}
  local walked = false
  return function(basename: string): {string}
    if not walked then
      walked = true
      local files, _ = Fs.walk(root, { skip = function(entry: string, name: string): boolean
        return entry == "o" or name == ".git" or left_alone(entry)
      end })
      for _, file in ipairs(files or {}) do
        local list: mut {string} = by_name[Fs.basename(file)] or {}
        list[#list + 1] = file
        by_name[Fs.basename(file)] = list
      end
    end
    return by_name[basename] or {}
  end
end

--- The list lengths and the resolver's count at the start of a file's links in [`fix.links`], so that what the file
--- adds is its verdict.
local record Said
  out: integer
  would: integer
  redefined: integer
  unchecked: integer
end

--- Recalls the verdict kept under `key` if each answer it was given is still the same, adding its lines to the lists
--- and its count to `resolver`'s count. Returns true if the verdict was recalled. Does not recall a verdict that
--- queried symbols which have changed and cannot be read now.
local function recall_links(memo: fix.LinkMemo, key: string, resolver: link_resolve.Resolver, out: mut {string},
                            would: mut {string}, redefined: mut {string}): boolean
  local text = memo.get(key)
  if text == nil then return false end
  local rows = check_memo.decode(text)
  -- If the symbols match what they were when the verdict was kept, every query returns the same answer without
  -- reading them.
  local symbols_same = false
  local said_now = resolver.context.symbols_said
  local symbols_row: integer? = nil
  local symbols_now: string? = nil
  for index, row in ipairs(rows) do
    if row[1] == "y" and said_now ~= nil then
      symbols_row, symbols_now = index, said_now()
      symbols_same = symbols_now ~= nil and symbols_now == row[2]
    end
  end
  for _, row in ipairs(rows) do
    local kind = row[2] or ""
    if row[1] == "a" and not (symbols_same and (kind == "s" or kind == "m")) and
        link_resolve.answer(resolver, kind, row[3] or "") ~= (row[4] or "") then
      return false
    end
  end
  -- Symbols that cannot be read look like symbols that name nothing, so equal answers prove nothing.
  if symbols_row ~= nil and not symbols_same and resolver.trouble ~= nil then return false end
  for _, row in ipairs(rows) do
    local field = row[2] or ""
    if row[1] == "b" then
      out[#out + 1] = field
    elseif row[1] == "w" then
      would[#would + 1] = field
    elseif row[1] == "d" then
      redefined[#redefined + 1] = field
    elseif row[1] == "c" then
      resolver.unchecked = resolver.unchecked + (math.tointeger(tonumber(field)) or 0)
    end
  end
  -- If the symbols changed but still give the same answer for each query, store the verdict again under their current
  -- value.
  if symbols_row ~= nil and symbols_now ~= nil and not symbols_same then
    local again: mut {{string}} = {}
    for index, row in ipairs(rows) do
      again[index] = if index == symbols_row then { "y", symbols_now } else row end
    end
    memo.put(key, check_memo.encode(again))
  end
  return true
end

--- Stores under `key` what the file's links added to the lists since `said`, along with each question its resolution
--- asked and the answer it was given. Once `resolver` has trouble reading the symbols, no file is stored, because
--- what it returns for a symbol from then on can be that trouble.
local function keep_links(memo: fix.LinkMemo, key: string, resolver: link_resolve.Resolver, said: Said, out: {string},
                          would: {string}, redefined: {string})
  local heard = resolver.heard
  if heard == nil or resolver.trouble ~= nil then return end
  local asked: mut {string} = {}
  for question in pairs(heard) do
    asked[#asked + 1] = question
  end
  table.sort(asked)
  local rows: mut {{string}} = { { "links 2" } }
  local said_now = resolver.context.symbols_said
  local read_symbols = false
  for _, question in ipairs(asked) do
    local kind = question:sub(1, 1)
    if kind == "s" or kind == "m" then read_symbols = true end
  end
  local symbols_now = if said_now ~= nil and read_symbols then said_now() else nil end
  if symbols_now ~= nil then rows[#rows + 1] = { "y", symbols_now } end
  for _, question in ipairs(asked) do
    local kind, ask = question:match("^(.-)%z(.*)$")
    if kind ~= nil and ask ~= nil then
      rows[#rows + 1] = { "a", kind, ask, link_resolve.answer(resolver, kind, ask) }
    end
  end
  for i = said.out + 1, #out do
    rows[#rows + 1] = { "b", assert(out[i]) }
  end
  for i = said.would + 1, #would do
    rows[#rows + 1] = { "w", assert(would[i]) }
  end
  for i = said.redefined + 1, #redefined do
    rows[#rows + 1] = { "d", assert(redefined[i]) }
  end
  rows[#rows + 1] = { "c", tostring(resolver.unchecked - said.unchecked) }
  memo.put(key, check_memo.encode(rows))
end

--- Returns the key under which the verdict for `file` is stored, built from its name, absolute path, file kind and
--- text.
local function link_key(memo: fix.LinkMemo, file: string, absolute: string, kind: string, source: string): string
  return check_memo.key(memo.salt, "links", file .. "\0" .. absolute .. "\0" .. kind .. "\0" .. source)
end

function fix.link_memo_in(db: Sqlite.Handle, salt: string): fix.LinkMemo
  return {
    get = function(key: string): string? return check_memo.get(db, "links", key) end,
    put = function(key: string, value: string) check_memo.put(db, "links", key, value) end,
    salt = salt,
  }
end

--- The minimum number of files [`fix.fan_links`] looks up to tell whether the memo holds few or most of them. A
--- shorter list is looked up in full.
local sampled <const> = 32

--- Computes in copies of this process ([`internal.build.memo_fan`]) the verdict for each file in `files` not in
--- `kept`, and stores it so [`fix.links`] does not have to resolve those files. `opened` runs in each copy, which
--- cannot use any database this process opened. It returns the context the copy resolves against and the function it
--- uses to recall reads, as [`fix.links`] takes them. If a sample of `files` shows that most are already in `kept`,
--- this function computes no verdicts, because reading and looking up each file twice costs a run with nothing to do
--- more than copies save. Returns the number of verdicts the copies computed.
function fix.fan_links(files: {string}, kept: fix.LinkMemo,
                       opened: function(): (link_resolve.Context, (function(file: string, source: string): links.Facts?)?)): integer
  local function missing(file: string): boolean
    local kind = link_files.kind_of(file)
    local source, _ = Fs.read(file)
    local absolute, _ = Fs.absolute(file)
    return kind ~= nil and source ~= nil and absolute ~= nil and
      kept.get(link_key(kept, file, absolute, kind, source)) == nil
  end
  local step = math.max(1, #files // sampled)
  local looked, missed = 0, 0
  for index = 1, #files, step do
    looked = looked + 1
    if missing(files[index]!) then missed = missed + 1 end
  end
  if missed * 2 < looked then return 0 end
  local due: mut {string} = {}
  for _, file in ipairs(files) do
    if missing(file) then due[#due + 1] = file end
  end
  return MemoFan.fan(#due, function(pieces: {integer}, keep: function(key: string, value: string))
    local context, recall = opened()
    local own: mut {string} = {}
    for _, index in ipairs(pieces) do
      own[#own + 1] = assert(due[index], "a piece is one of the files due")
    end
    local _ = fix.links(context, own, "check", nil, {
      get = function(_key: string): string? return nil end,
      put = keep,
      salt = kept.salt,
    }, recall)
  end, kept.put)
end

--- Checks the links in `files` ([`internal.build.links`]) and returns each problem as `file:line: link: ...`, using
--- the file name as given. A file that cannot be read produces a line of its own. Each link target is looked up in
--- `context`, once for all the files. A note reports how many links were not checked against symbols missing from
--- `context`.
---
--- A Teal file's links are read from the new syntax tree ([`internal.build.syntax_links`]), and the file is written
--- with its spans linked at their own positions, never laid out.
---
--- When `mode` is "write", this function links each plain span that [`internal.build.links`]'s `rewrite` would link,
--- writes the file, and checks its links as written. When `mode` is "check", it lists each such span in `would` and
--- writes nothing. With no `mode`, no plain span is checked. "write" writes no link and no definition once `context`
--- reports that its symbols are stale, because the tree does not build. A span that the last build read one way may
--- name two symbols, or a different symbol, in the current tree. A note counts what it left.
---
--- For a file's parsed facts, this function uses its entry in `facts`, else what `recall` returns for its current
--- text, else parses the file again.
function fix.links(context: link_resolve.Context, files: {string}, mode?: string,
                   facts?: {string: links.Facts}, kept?: fix.LinkMemo,
                   recall?: function(file: string, source: string): links.Facts?): fix.Linked
  local known: {string: links.Facts} = facts or {}
  -- A path the tree ignores cannot be a link target. Only this layer checks ignored paths: `context` belongs to the
  -- build, so a wrapped copy is enough.
  local left_alone = ignored.of(context.root, ignored_notice)
  local guarded: link_resolve.Context = {
    root = context.root,
    kind = function(path: string): string?
      if path:sub(1, #context.root + 1) == context.root .. "/" and left_alone(path:sub(#context.root + 2)) then
        return nil
      end
      return context.kind(path)
    end,
    read = context.read,
    symbols = context.symbols,
    member = context.member,
    real = context.real,
    unbuilt = context.unbuilt,
    refused = context.refused,
    ignored = left_alone,
    apart = context.apart,
    stale = context.stale,
    since = context.since,
    named_files = context.named_files or named_files(context.root, left_alone),
    symbols_said = context.symbols_said,
  }
  local resolver = link_resolve.resolver(guarded)
  local out: mut {string} = {}
  local would: mut {string} = {}
  local redefined: mut {string} = {}
  local rewritten: mut {string} = {}
  -- Spans "write" left plain and files whose definitions it left unchanged because the symbols are stale.
  local left = 0
  local undefined = 0
  local stale = context.stale or function(): string? return nil end
  -- Only a check keeps its verdicts: a run that writes a file reads it as written.
  local memo = if mode == "check" then kept else nil end
  for _, file in ipairs(files) do
    local kind = link_files.kind_of(file)
    local source, read_trouble = Fs.read(file)
    local absolute, absolute_trouble = Fs.absolute(file)
    local key = ""
    local recalled = false
    if memo ~= nil and source ~= nil and absolute ~= nil and kind ~= nil then
      key = link_key(memo, file, absolute, kind, source)
      recalled = recall_links(memo, key, resolver, out, would, redefined)
    end
    if recalled then
      -- Its verdict stands: each answer its links were given is the same.
    elseif source == nil then
      local said = file .. ": " .. tostring(read_trouble)
      out[#out + 1] = said
    elseif absolute == nil then
      local said = file .. ": " .. tostring(absolute_trouble)
      out[#out + 1] = said
    elseif kind ~= nil then
      -- Starting counts so what this file adds to each list can be kept as its verdict.
      local said: Said = { out = #out, would = #would, redefined = #redefined, unchecked = resolver.unchecked }
      if memo ~= nil then resolver.heard = {} end
      local given = known[file]
      if given == nil and recall ~= nil then given = recall(file, source) end
      if mode ~= nil then
        local linked = SyntaxLinks.rewrite(resolver, file, absolute, kind, source, given)
        if linked.source ~= source and mode == "check" then
          for _, line in ipairs(linked.linked) do
            would[#would + 1] = line
          end
          if linked.redefined then
            redefined[#redefined + 1] = file .. ": link: its definitions would be rewritten"
          end
        elseif linked.source ~= source and stale() ~= nil then
          -- Asked after the rewrite: its first look at a symbol is what finds that the tree does not build.
          left = left + #linked.linked
          if linked.redefined then undefined = undefined + 1 end
        elseif linked.source ~= source then
          local text, trouble = relaid(kind, linked.source)
          if text == nil then
            out[#out + 1] = file .. ": link: " .. trouble
          else
            local why = Put.over(file, source, text)
            if why == "" then
              source = text
              rewritten[#rewritten + 1] = file
            else
              out[#out + 1] = why
            end
          end
        end
      end
      for _, line in ipairs(SyntaxLinks.check(resolver, file, absolute, kind, source, given)) do
        out[#out + 1] = line
      end
      if memo ~= nil then
        keep_links(memo, key, resolver, said, out, would, redefined)
        resolver.heard = nil
      end
    end
  end
  local resolver_trouble = resolver.trouble
  if resolver_trouble ~= nil then
    out[#out + 1] = "links: reading the symbols: " .. resolver_trouble
  end
  local notes: mut {string} = {}
  if resolver.unchecked > 0 then
    notes[1] = "links: " .. plural.count(resolver.unchecked, "link") ..
      " to a symbol not checked: " .. tostring(context.unbuilt())
  end
  if left > 0 then
    notes[#notes + 1] = "links: " .. plural.count(left, "plain reference") .. " not linked: the tree does not build"
  end
  if undefined > 0 then
    notes[#notes + 1] = "links: the definitions of " .. plural.count(undefined, "Markdown file") ..
      " not rewritten: the tree does not build"
  end
  return { broken = out, notes = notes, would = would, redefined = redefined, rewritten = rewritten }
end

local type LinkSource = fix.LinkSource

--- Stores in `target`'s `unbuilt` field why the build run to resolve a link failed.
local function leave_why(target: LinkSource, why: string)
  target.unbuilt = why
end

--- Returns the link source `fix` uses to resolve links in the project at `root`. Its databases (`databases`, as
--- [`docs.databases`] returns) are opened when a link first names a symbol. `rebuild_here` builds the project first
--- so edits are visible. A run whose own checks already built the tree returns that result and builds nothing.
---
--- Outside cosmic's own tree (`own`), a project with no projection after that build runs (because the build failed or
--- `rebuild_here` made none) has no symbols of its own yet. The context reports that instead of failing links to
--- them.
---
--- `close` closes what was opened. If the build fails, the reason is stored in `unbuilt`. The files the build
--- refused, listed by `refused` once it has run ([`rebuild.refused`]), are the modules the context reports as not
--- built ([`Context.refused`]). A build that refused only files apart from the tool still builds ([`rebuild.apart`])
--- and lists those files too.
function fix.link_context(root: string, own: boolean,
                          rebuild_here: function(string): boolean, string,
                          databases: function(): docs.Sources,
                          refused?: function(): {string}): fix.LinkSource
  local opened: mut {docs.Sources} = {}
  local source: fix.LinkSource?
  local not_built: mut {string: boolean} = {}
  local function open(): Doc.View?, string
    local rebuilt, rebuild_trouble = rebuild_here(voice.verb)
    if not rebuilt then
      -- Opened only once the context below is made and holds this source.
      leave_why(assert(source, "the link context opened before it was made"), rebuild_trouble)
    end
    if refused ~= nil then
      for _, file in ipairs(refused()) do
        not_built[file] = true
      end
    end
    local found = databases()
    opened[1] = found
    return docs.view(found.handles, found.public)
  end
  -- Returns the opened view, or nil and an error message if it could not be opened. Opens the view once, whether the
  -- symbols or their digest asks first.
  local viewed: mut {Doc.View} = {}
  local view_failure: mut {string} = {}
  local function view(): Doc.View?, string
    if viewed[1] ~= nil then return viewed[1], "" end
    if view_failure[1] ~= nil then return nil, view_failure[1] end
    local made, why = open()
    if made == nil then
      view_failure[1] = why
      return nil, why
    end
    viewed[1] = made
    return made, ""
  end
  local function unbuilt(): string?
    if own then return nil end
    local built_before_status, _ = Fs.status(build_paths.resolve(root).projection)
    local built_before = built_before_status ~= nil and built_before_status.exists
    if built_before == true then return nil end
    return "the project has no projection yet (`cosmic build`, `cosmic test` or `cosmic fix` makes one)"
  end
  local function close()
    for _, each in ipairs(opened) do
      for _, handle in ipairs(each.opened) do
        local _, _ = handle:close()
      end
    end
  end
  local context = links.context(root, view, unbuilt)
  -- Returns a string identifying what the view's databases hold: the signature of each opened projection, which
  -- changes when other docs are written ([`internal.build.writer`]'s `signature_sql`), and the binary's identity for
  -- its own database. Returns nil if a database has no signature or if the store holds a database beside the
  -- binary's.
  local said_known = false
  local said_cache: string? = nil
  local function said(): string?
    local made, _ = view()
    local found = opened[1]
    if made == nil or found == nil then return nil end
    local owned: mut {Sqlite.Handle: boolean} = {}
    for _, handle in ipairs(found.opened) do
      owned[handle] = true
    end
    local parts: mut {string} = { "symbols 1" }
    local borrowed = 0
    for index, handle in ipairs(found.handles) do
      local public = if found.public[index] == true then "public" else "own" end
      if owned[handle] == true then
        local row, _ = handle:one("SELECT value FROM meta WHERE key = 'projected'")
        local signature = if row ~= nil then row:as_text(1) else nil end
        if signature == nil or signature == "" then return nil end
        parts[#parts + 1] = public .. " " .. signature
      else
        borrowed = borrowed + 1
        parts[#parts + 1] = public .. " binary " .. (Store.meta("boot_hash") or "")
      end
    end
    if borrowed > 1 or Store.booting() then return nil end
    return Hash.hex_sha256(table.concat(parts, "\n"))
  end
  -- The view opens once a run, so what it says is worked out once.
  context.symbols_said = function(): string?
    if not said_known then said_known, said_cache = true, said() end
    return said_cache
  end
  -- A module's file is its name's path, or the `init.tl` of the directory it names.
  -- `internal/ci/` also runs on the pinned release from a copy of it alone, whose `check` refuses a link it cannot follow.
  if own then context.apart = identity.runs_apart end
  context.refused = function(module: string): boolean
    local path = module:gsub("%.", "/")
    return not_built[path .. ".tl"] == true or not_built[path .. "/init.tl"] == true
  end
  -- The build that failed left the last one's symbols as they were.
  context.stale = function(): string?
    local why = assert(source, "the link context was asked before it was made").unbuilt
    if why == nil then return nil end
    local files: mut {string} = {}
    for file in pairs(not_built) do
      files[#files + 1] = file
    end
    if #files == 0 then
      return "the build fails (" .. (why:match("^[^\n]*") or why) .. ")"
    end
    table.sort(files)
    return "the build refuses " .. table.concat(files, ", ", 1, math.min(#files, 3)) ..
      (if #files > 3 then " and " .. tostring(#files - 3) .. " more" else "" end)
  end
  -- The database records the file path and source hash that the build read for each module.
  context.since = function(module: string): string?
    local found = opened[1]
    if found == nil then return nil end
    for _, handle in ipairs(found.handles) do
      local row, _ = handle:one("SELECT file, CAST(source_hash AS TEXT) FROM modules WHERE path = ?1", { { text = module } })
      if row ~= nil then
        local text, _ = Fs.read(root .. "/" .. row:text(1))
        return if text ~= nil and Hash.hex_sha256(text) == row:text(2) then nil else "changed" end
      end
    end
    return "new"
  end
  source = { context = context, close = close }
  return source
end

--- A file whose exported functions are compared with the standard library's.
local record Compared
  file: string
  --- The module it declares.
  module: string
  candidates: {near.Candidate}
end

--- Returns `near`'s notes on the exported functions of `files`, one line per note as `file:line: message`. A test, an
--- example, a declaration file, or a file outside `root` offers nothing to compare.
---
--- The module a file declares is derived from its path under `root`, as the build names it (`a/b.tl` and
--- `a/b/init.tl` are both `a.b`). `databases` lists the databases where the standard library's docs are read, in
--- search order. fix's `run` passes [`Store.databases()`]. `ready` holds pre-parsed candidates for each file
--- ([`FixRead.candidates_from`]). Any file missing from `ready` is read and parsed again.
function fix.notes(root: string, files: {string}, databases: {Sqlite.Handle},
                   ready?: {string: {near.Candidate}}): {string}
  -- Each file's path is resolved, so the root must be too: on macOS a
  -- temporary directory is under /var, a link to /private/var.
  local resolved_root, _ = Fs.absolute(root)
  local base = resolved_root or root
  local compared: mut {Compared} = {}
  local all: mut {near.Candidate} = {}
  for _, file in ipairs(files) do
    local plain = FixRead.compared(file)
    local absolute, _ = Fs.absolute(file)
    local relative: string? = nil
    if plain and absolute ~= nil then
      local within, _ = Fs.relative(absolute, base)
      relative = within
    end
    local candidates: {near.Candidate}? = nil
    if relative ~= nil and relative:sub(1, 3) ~= "../" then
      candidates = if ready ~= nil then ready[file] else nil end
      if candidates == nil then
        local source, _ = Fs.read(file)
        if source ~= nil then
          candidates = FixRead.written_candidates_of(source, file)
        end
      end
    end
    if candidates ~= nil and relative ~= nil then
      local module = relative:gsub("%.tl$", ""):gsub("/init$", ""):gsub("/", ".")
      compared[#compared + 1] = { file = file, module = module, candidates = candidates }
      table.move(candidates, 1, #candidates, #all + 1, all)
    end
  end
  local known, known_trouble = near.known(databases, all)
  if known == nil then
    return { "comparing with the standard library: " .. known_trouble }
  end
  local prepared = near.index(known)
  local out: mut {string} = {}
  for _, one in ipairs(compared) do
    for _, note in ipairs(near.notes(one.module, one.candidates, known, prepared)) do
      out[#out + 1] = one.file .. ":" .. note
    end
  end
  return out
end

function fix.note_fails(root: string, line: string, own: boolean): boolean
  if not own then return false end
  local named = line:match("^([^:]*):") or ""
  local absolute, _ = Fs.absolute(named)
  if absolute == nil then return false end
  local relative, _ = Fs.relative(absolute, root)
  return relative ~= nil and tree_checks.standard(relative)
end

--- What the phases of [`fix_verb`] pass on to each other.
local record Fix
  argv: {string}
  started: integer

  -- What the run is asked ([`fix.Asked`]), and where it runs.
  mut checking?: boolean
  mut paths?: {string}
  mut changes_only?: boolean
  --- The `Old=new` argument of `--rename`, applied before the rest of the run ([`rename_first`]).
  mut rename?: string
  --- The files `--rename` wrote, root-relative ([`rename_first`]).
  mut renamed?: {string}
  --- The module of the member `--rename` renamed ([`rename_first`]).
  mut renamed_module?: string
  mut root?: string
  mut standing?: tree.Standing

  -- The files chosen ([`choose_files`]).
  mut picked?: fix.Chosen
  mut every?: fix.Chosen

  -- What the run has found so far ([`start_tally`] onward).
  mut files?: {string}
  mut counted?: integer
  mut changed?: mut {string}
  --- The changed files whose only change was a link written.
  mut link_only?: {string:boolean}
  --- For a run that writes nothing, the number of error rewrites `cosmic fix` would make in the named files.
  mut mendable?: integer
  --- The files checked alone that the checker refuses, as the run named them ([`check_alone`]).
  mut apart_refused?: {string: boolean}
  mut failures?: mut {string}
  --- The Teal files that are not laid out, which a check fails on ([`lay_out_teal`]).
  mut unlaid?: {string}
  --- For each of those files, what its layout changes, as a unified diff ([`fix.layout_diff`]).
  mut unlaid_diff?: {string:string}

  -- The C ([`lay_out_c`]).
  mut c_files?: {string}

  -- The Teal ([`lay_out_teal`]). `facts` holds link facts only for files not kept in the read memo. Links read the
  -- other files back from the memo using `read_salt` ([`recall_reads`]).
  mut facts?: {string: links.Facts}
  mut read_salt?: string
  mut ready?: mut {string: {near.Candidate}}

  --- What main's checks passed, and whether it was looked for ([`landed_of`]).
  mut landed?: Landed
  mut landed_asked?: boolean

  -- The build's refusal ([`find_unbuilt`]).
  mut unbuilt?: string
  -- The files that build refused ([`rebuild.refused`]), as it left them.
  mut unbuilt_files?: {string}
  -- True if that build left the projection matching the current tree (it built or its run stamp held), not refused,
  -- unchecked or of another schema. Later readers do not need to build it again.
  mut fresh?: boolean

  -- The tree checks ([`run_tree_checks`]).
  mut findings?: mut {string}
  --- Why their build of the whole tree failed, if it did.
  mut tree_unbuilt?: tree_checks.Unbuilt
  -- True if a narrowed run's build failed. `unbuilt` is also set when the build passed and left out a file apart that
  -- the run names. In that case, the projection matches the current tree.
  mut build_failed?: boolean
  --- The check of `internal/ci/` on the pinned release, running beside the tree's ([`internal.build.fix.pinned_ci`]).
  mut ci?: PinnedCi.Started

  -- The links ([`check_links`]).
  mut linked_out?: fix.Linked
  mut links_unbuilt?: string
end

--- Applies the `--rename` requested on the command line ([`internal.build.fix.rename`]) before the run lays out and
--- builds the tree. Returns the exit code if the rename is refused, or nil otherwise.
local function rename_first(ctx: Fix): integer?
  local Rename = require("internal.build.fix.rename")
  local old, new = Rename.parse(assert(ctx.rename))
  if old == nil then
    voice.complain(tostring(new))
    return 2
  end
  local done, trouble = Rename.run(assert(ctx.root), assert(ctx.standing).own, old, assert(new))
  if done == nil then
    voice.complain("--rename: " .. tostring(trouble))
    return 5
  end
  if #done.left > 0 then
    voice.complain("--rename left " .. String.counted(#done.left, "line") .. " listed above: edit them by hand")
    return 1
  end
  ctx.renamed = done.written
  ctx.renamed_module = done.module
  return nil
end

--- Hands the rest of a `--rename` command to a tool built from the renamed tree, with `paths` for it to check, as the
--- next command after a manual edit would. The running tool's own documentation and code still hold the old name.
--- Returns the exit code to stop with, or nil to continue when the tool is not part of what was renamed, as in a
--- project.
local function go_on_rebuilt(ctx: Fix, paths: {string}): integer?
  if not assert(ctx.standing).own or #(ctx.renamed or {}) == 0 then return nil end
  -- This run may have been entered by a rebuild itself, and the tree has moved since.
  reboot.release_entry()
  -- Paths are relative to the root (the working directory), because the command line is also shown to the user.
  local from_root: mut {string} = {}
  for _, path in ipairs(paths) do
    from_root[#from_root + 1] = path:sub(#assert(ctx.root) + 2)
  end
  local line = require("internal.build.fix.rename").rest(ctx.argv, from_root)
  local code = reboot.stale_exit(line)
  if code ~= nil then
    voice.complain("--rename: the files are renamed, but not laid out or checked: once the tool builds, run cosmic " ..
        table.concat(line, " "))
  end
  return code
end

--- Starts the check of `internal/ci/` on the pinned release beside a run over the whole tree.
local function start_projects(ctx: Fix)
  if not assert(ctx.picked).whole then return end
  if PinnedCi.applies(assert(ctx.root)) then
    ctx.ci = PinnedCi.start(assert(ctx.root))
  end
end

--- Chooses the files the run covers, narrowing them for `--changed`.
--- Returns the exit code when the choice fails, else nil.
local function choose_files(ctx: Fix): integer?
  local root = assert(ctx.root)
  local paths = assert(ctx.paths)
  -- A run of `--changed` starts from the whole tree, which it narrows.
  local covered: {string} = paths
  -- Passing the root (`cosmic check .`) means the whole tree. Its files then get the same names as in a run with no
  -- paths, so what is stored by file name uses one row for both.
  if ctx.changes_only == true or (#paths == 1 and Fs.absolute(paths[1]) == Fs.absolute(root)) then
    covered = {}
  end
  local standing, standing_trouble = tree.standing(root)
  if standing == nil then
    log:complain(standing_trouble)
    return 5
  end
  ctx.standing = standing
  local picked, list_trouble = fix.chosen(root, covered, standing)
  if picked == nil then
    log:complain(list_trouble)
    return 5
  end
  if ctx.changes_only == true then
    if not picked.whole then
      voice.complain("--changed covers only cosmic's own tree, whose checks span files")
      return 2
    end
    picked = fix.narrowed(root, picked, paths, Store.databases())
    local widened = picked.widened
    local c_widened = picked.c_widened
    if widened ~= nil then
      voice.say("--changed: laying out the whole tree, since " .. widened)
    elseif c_widened ~= nil then
      voice.say("--changed: laying out every C file and " .. plural.count(#picked.files + #picked.flow_files,
        "other file") .. " of the paths named, since " .. c_widened .. "; the checks spanning files " ..
          "cover the whole tree")
    else
      voice.say("--changed: laying out " .. plural.count(#picked.files + #picked.c_files +
          #picked.flow_files, "file") .. " of the paths named; the checks spanning files " ..
          "cover the whole tree")
    end
  end
  ctx.picked = picked
  -- A rename's run starts them once the rename is made ([`fix_verb`]).
  if ctx.rename == nil then start_projects(ctx) end
  -- What the checks spanning files cover: a run of `--changed` lays out
  -- only some of it.
  local every = picked.every
  if every == nil then every = picked end
  ctx.every = every
  return nil
end

--- Starts what the run reports: the files it covers and the failures
--- the choice already holds.
local function start_tally(ctx: Fix)
  local picked = assert(ctx.picked)
  local files = picked.files
  ctx.files = files
  -- Refused paths still count toward the files the run covers, so the summary counts failures against all requested
  -- paths rather than only the accepted paths.
  ctx.counted = #files + #picked.c_files + #picked.flow_files + #picked.checked +
    #picked.templates + #picked.refused
  local failures: mut {string} = {}
  ctx.changed = {}
  ctx.failures = failures
  for _, why in ipairs(picked.refused) do
    failures[#failures + 1] = why
  end
end

--- Parses each template, which has no layout to write back. A template the compiler refuses fails the run with its
--- reason (`file:line:col: ...`).
local function check_templates(ctx: Fix)
  local picked = assert(ctx.picked)
  local failures = assert(ctx.failures)
  for _, file in ipairs(picked.templates) do
    local source, read_trouble = Fs.read(file)
    if source == nil then
      local said = tostring(read_trouble)
      failures[#failures + 1] = said
    else
      local made, why = template.compile(source, file)
      if made == nil then
        local said = tostring(why)
        failures[#failures + 1] = said
      end
    end
  end
end

--- Returns what main's checks passed for the run's tree ([`Landed.at`]), found once.
local function landed_of(ctx: Fix): Landed?
  if ctx.landed_asked ~= true then
    ctx.landed_asked = true
    ctx.landed = require("internal.build.landed").at(assert(ctx.root))
  end
  return ctx.landed
end

--- Lays out and checks the C files, then lays out the YAML.
local function lay_out_c(ctx: Fix)
  local picked = assert(ctx.picked)
  local root = assert(ctx.root)
  local changed: mut {string} = assert(ctx.changed)
  local failures: mut {string} = assert(ctx.failures)
  -- The C is compiled from the root, so a path named from elsewhere is
  -- taken relative to it.
  local c_files: mut {string} = {}
  for _, file in ipairs(picked.c_files) do
    -- A path that cannot be resolved, or lies outside the root, is
    -- refused below either way; the failure line says why.
    local absolute, _ = Fs.absolute(file)
    local rest: string? = nil
    if absolute ~= nil then
      local relative, _ = Fs.relative(absolute, root)
      rest = relative
    end
    if rest ~= nil and rest ~= "." then
      c_files[#c_files + 1] = rest
    else
      failures[#failures + 1] = file .. ": C is checked only inside the tree"
    end
  end
  ctx.c_files = c_files
  local compiled: mut {string} = {}
  -- Files the C formatter found already laid out are recorded like Teal formatter results
  -- ([`internal.build.fix.laid`]), so a file whose text and layout have not changed is not laid out again.
  local layouts: Sqlite.Handle? = nil
  local kept: laid.Kept? = nil
  if #c_files > 0 then
    local opened, _ = Sqlite.open(build_paths.resolve(root).translate_check, { writable = true })
    layouts = opened
    if opened ~= nil then kept = laid.begin_c(opened) end
  end
  local layout_failed = false
  for _, file in ipairs(c_files) do
    local source, read_trouble = Fs.read(root .. "/" .. file)
    local out, layout_trouble: string?, string
    if source ~= nil then
      out, layout_trouble = laid.lay_out_c(kept, source, require("internal.build.c").laid_out)
      if out == nil then layout_failed = true end
    else
      layout_trouble = tostring(read_trouble)
    end
    if out == nil then
      failures[#failures + 1] = file .. ": " .. layout_trouble
    elseif out ~= source then
      local why = if ctx.checking == true or source == nil then "" else Put.over(root .. "/" .. file, source, out) end
      if why == "" then
        changed[#changed + 1] = file
      else
        failures[#failures + 1] = why
      end
    end
    if String.ends_with(file, ".c") then compiled[#compiled + 1] = file end
  end
  if kept ~= nil then
    laid.finish(kept, picked.whole == true and picked.every == nil and not layout_failed)
  end
  if layouts ~= nil then
    local _, _ = layouts:close()
  end
  -- Compile check results for each file are kept in the build directory, so a file whose inputs have not changed is
  -- not compiled again. Without the memo, every file is compiled.
  local memo: Sqlite.Handle? = nil
  if #compiled > 0 then
    local opened, _ = Sqlite.open(build_paths.resolve(root).translate_check, { writable = true })
    memo = opened
  end
  -- The core's own C is also run through clang's static analyzer.
  local analyze: mut {string: boolean} = {}
  for _, file in ipairs(compiled) do
    if require("internal.build.c").analyzed(under(root, file) or file) then analyze[file] = true end
  end
  -- Every variant's dump is made under the core's warnings, so a warning in a macOS or aarch64 branch fails here
  -- instead of only in that leg's CI.
  local outcomes: {c_check.Outcome} = {}
  if #compiled > 0 then
    outcomes = require("internal.build.c").check(root, compiled, nil, nil, memo, analyze, true, function(): Landed?
      return if ctx.standing ~= nil and assert(ctx.standing).own then landed_of(ctx) else nil end
    end)
  end
  if memo ~= nil then
    local _, _ = memo:close()
  end
  for _, outcome in ipairs(outcomes) do
    local findings = outcome.findings
    if findings == nil then
      table.insert(failures, outcome.file .. ": " .. assert(outcome.trouble))
    else
      for _, f in ipairs(findings) do
        local variants = f.variants
        -- List the variants only when the finding did not appear in every variant checked for the file.
        local seen = if variants ~= nil and #variants < #assert(outcome.variants) then
          " [" .. table.concat(variants, ", ") .. "]" else "" end
        table.insert(failures, f.file .. ":" .. tostring(f.line) .. ": " .. f.rule ..
            " in " .. f.within .. seen .. ": " .. f.message)
      end
    end
  end
  fix.lay_out(picked.flow_files, ctx.checking == true, changed, failures)
end

--- Maximum number of diff lines [`fix.layout_diff`] shows.
local LAYOUT_DIFF_LINES <const> = 40

--- Returns the unified diff from `source` to `would` for `file`. Truncates after [`LAYOUT_DIFF_LINES`] lines with a
--- trailing line that gives the remaining count.
function fix.layout_diff(file: string, source: string, would: string): string
  local text = Diff.unified(Diff.lines(source, would), { old_name = file, new_name = file })
  local lines: mut {string} = {}
  for line in text:gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  if #lines <= LAYOUT_DIFF_LINES then return (text:gsub("\n$", "")) end
  local shown: mut {string} = {}
  for i, line in ipairs(lines) do
    if i > LAYOUT_DIFF_LINES then break end
    shown[#shown + 1] = line
  end
  shown[#shown + 1] = "... " .. plural.count(#lines - LAYOUT_DIFF_LINES, "more line")
  return table.concat(shown, "\n")
end

--- Returns the check message for `file` when it is not laid out and also has errors, used in place of
--- [`fix.layout_diff`].
function fix.unlaid_and_refused(file: string): string
  return "not laid out  " .. file .. "; `cosmic fix` lays it out"
end

--- Returns true if `file`, a Teal file covered by `cosmic fix` over `root`, is checked and never laid out: core Teal
--- in cosmic's own tree (`own`). A whole-tree run skips it (`not_source`), so a run that names a core Teal file also
--- leaves its layout unchanged instead of rewriting lines the whole-tree check accepts.
function fix.left_unlaid(root: string, file: string, own: boolean): boolean
  if not own then return false end
  local real_root, _ = Fs.absolute(root)
  local real, _ = Fs.absolute(file)
  return real_root ~= nil and real ~= nil and real:sub(1, #real_root + 6) == real_root .. "/core/"
end

--- Lays out the Teal file `file` (text `source`, parsed as `chunk`) with [`internal.build.fix.format`]. Optional
--- `layout` builds the layout to check, as `format` does. A passing layout is written unless `checking` is true; a
--- file the formatter refuses, or whose layout the parser refuses, is never written. `kept` is the memo of files
--- already found laid out ([`internal.build.fix.laid`]). `held` is the file's text on disk when `source` is the text
--- with its syntax errors fixed.
function fix.lay_out_source(file: string, source: string, chunk: Ast.Chunk, checking: boolean, kept: laid.Kept?,
                            layout?: Format.Layouter, held?: string): fix.Laid
  local result = laid.format(kept, source, file, layout)
  local text = result.text
  if text == nil then
    return { state = "refused", text = source, chunk = chunk, why = result.why }
  elseif text == (held or source) then
    return { state = "laid", text = text, chunk = chunk, why = "" }
  end
  if checking then
    return { state = "unlaid", text = source, chunk = chunk, why = "", would = text }
  end
  -- Later phases read the written file, so a layout that fails to parse is refused without writing.
  local again, again_refusal = SyntaxNode.parse(text, file)
  if again == nil then
    return { state = "refused", text = source, chunk = chunk, why = file .. ": its layout does not parse: " .. again_refusal }
  end
  local why = Put.over(file, held or source, text)
  if why ~= "" then return { state = "unwritten", text = source, chunk = chunk, why = why } end
  return { state = "written", text = text, chunk = again, why = "" }
end

--- Returns a mutable copy of `list` that a phase can append to and return, because the lists on `ctx` are views.
local function copied(list: {string}): mut {string}
  local out: mut {string} = {}
  for _, item in ipairs(list) do
    out[#out + 1] = item
  end
  return out
end

--- The kind of the check memo that keeps what was read off each Teal file ([`internal.build.fix.read_memo`]).
local READS <const> = "read"

--- Returns `source` for the unparseable Teal file `file` with every syntax error fix applied, and a line describing
--- each fix in the format of [`internal.build.fix.rewrites`]. Returns nil and an empty list if any error has no fix
--- ([`SourceParse.mended`]).
local function mended_syntax(file: string, source: string): string?, {string}
  local dialect: Ast.Dialect = if String.ends_with(file, ".d.tl") then "decl" else "tl" end
  local given = SourceParse.source(Declarations.module_of(file), file, source, dialect)
  local mended = SourceParse.mended(given)
  if mended == nil then return nil, {} end
  local told: mut {string} = {}
  for _, m in ipairs(mended.made) do
    local was, now = String.trim(m.was), String.trim(m.now)
    told[#told + 1] = file .. ":" .. tostring(m.y) .. ":" .. tostring(m.x) .. ": " .. m.code .. ": " ..
      (if was == "" then "`" .. now .. "` written" elseif now == "" then "`" .. was .. "` deleted" else
        "`" .. was .. "` -> `" .. now .. "`" end)
  end
  return mended.text, told
end

--- Returns true if `source` for the Teal file `file` does not parse and `cosmic fix` writes the fixes that make it
--- parse.
function fix.mends_syntax(file: string, source: string): boolean
  local mended, _ = mended_syntax(file, source)
  return mended ~= nil
end

function fix.read_teal(given: fix.TealGiven): fix.TealRead
  local files = given.files
  local failures: mut {string} = {}
  local changed: mut {string} = {}
  local checking = given.checking
  local picked = given.picked
  local parsed = 0
  -- Link facts collected from each Teal file's parse.
  local facts: mut {string: links.Facts} = {}
  -- What the notes compare of each file.
  local ready: mut {string: {near.Candidate}} = {}
  -- Files the formatter found already laid out are kept in the build directory, so a file whose text and formatter
  -- have not changed is not formatted again. Without the memo, every file is formatted.
  local memo: Sqlite.Handle? = nil
  local kept: laid.Kept? = nil
  if #files > 0 then
    local opened, _ = Sqlite.open(build_paths.resolve(given.root).translate_check, { writable = true })
    memo = opened
    if memo ~= nil then kept = laid.begin(memo) end
  end
  -- Each file's text is read once and formatted first in copies of the process if many files are not known to be laid
  -- out.
  local read: mut {string: string} = {}
  local unread: mut {string: string} = {}
  local pairs_of: mut {{string}} = {}
  for _, file in ipairs(files) do
    local source, read_trouble = Fs.read(file)
    if source == nil then
      unread[file] = tostring(read_trouble)
    else
      read[file] = source
      pairs_of[#pairs_of + 1] = { file, source }
    end
  end
  if kept ~= nil then
    local landed = given.landed
    if landed ~= nil and given.own and picked.whole then
      local _ = laid.settle(kept, pairs_of, landed)
    end
    local _ = laid.fan(kept, pairs_of)
  end
  -- What was read from each file is also kept by path and text, so a file already laid out is not parsed again. Only
  -- a whole-tree run stores what the tree checks read from each file, so only its reads are kept.
  local reads_kept = false
  local read_salt = ""
  if memo ~= nil and kept ~= nil then
    local prepared, _ = check_memo.prepare(memo, READS, true)
    reads_kept = prepared
    read_salt = ReadMemo.salt(given.root)
  end
  -- A whole-tree run reads in copies the files that are already laid out and missing from the memo.
  if reads_kept and picked.whole and kept ~= nil then
    local due: mut {{string}} = {}
    for _, pair in ipairs(pairs_of) do
      local file, source = pair[1] or "", pair[2] or ""
      local key = check_memo.key(read_salt, "tl", file .. "\0" .. source)
      if check_memo.get(assert(memo), READS, key) == nil and laid.known(kept, source, file) then
        due[#due + 1] = { file, source, key }
      end
    end
    local _ = ReadFan.fan(assert(memo), READS, due)
  end
  local rewrote: mut {string} = {}
  local unlaid: mut {string} = {}
  local unlaid_diff: mut {string:string} = {}
  -- A run over the whole tree covers no core Teal to ask about.
  local own_tree = given.own and not picked.whole
  local root = given.root
  local function core_teal(file: string): boolean
    return fix.left_unlaid(root, file, own_tree)
  end
  for _, file in ipairs(files) do
    local source = read[file]
    local read_trouble = unread[file]
    local read_key = if reads_kept then check_memo.key(read_salt, "tl", file .. "\0" .. (source or "")) else "" end
    local held: ReadMemo.Read? = nil
    if reads_kept and source ~= nil then
      local text = check_memo.get(assert(memo), READS, read_key)
      -- Link data stays in the memo until link checking asks for it ([`recall_reads`]); only the rest is decoded
      -- here.
      if text ~= nil then held = ReadMemo.decode(text, true) end
    end
    if source ~= nil and held ~= nil and laid.format(kept, source, file).text == source then
      FixRead.take(file, source, held, nil, ready)
    elseif source == nil then
      failures[#failures + 1] = read_trouble or (file .. ": not read")
    else
      parsed = parsed + 1
      local whole = SyntaxNode.parsed(source, file)
      -- If every syntax error in a file has a respelling fix ([`Parser.Repair`]), the file is read and written with
      -- those fixes. A run over the whole of cosmic's own tree leaves those fixes to a run that names the files, as
      -- [`make_rewrites`] does.
      local mended: string? = nil
      local mends: {string} = {}
      if #whole.errors > 0 and not picked.whole and not core_teal(file) then
        mended, mends = mended_syntax(file, source)
        if checking and mended ~= nil then
          -- Counted, and the file left as it is.
          for _, line in ipairs(mends) do
            rewrote[#rewrote + 1] = line
          end
          mended = nil
        end
      end
      local told: mut {string} = {}
      for _, e in ipairs(whole.errors) do
        told[#told + 1] = SyntaxNode.error_line(file, e)
      end
      local refusal = table.concat(told, "\n")
      if mended ~= nil then whole = SyntaxNode.parsed(mended, file) end
      local chunk = whole.chunk
      if #whole.errors > 0 then
        failures[#failures + 1] = refusal
      else
        local done: fix.Laid = if core_teal(file) then { state = "laid", text = source, chunk = chunk, why = "" }
          else fix.lay_out_source(file, mended or source, chunk, checking, kept, nil, source) end
        if done.state == "unlaid" then
          unlaid[#unlaid + 1] = file
          if done.would ~= nil then
            unlaid_diff[file] = fix.layout_diff(file, source, done.would)
          end
        elseif done.state == "written" then
          changed[#changed + 1] = file
          if mended ~= nil then
            for _, line in ipairs(mends) do
              rewrote[#rewrote + 1] = line
            end
          end
        elseif done.state ~= "laid" then
          -- The syntax errors of a file that could not be written with their fixes are still its errors.
          failures[#failures + 1] = if mended ~= nil then refusal .. "\n" .. done.why else done.why end
        end
        chunk = done.chunk
        local text = done.text
        local made = FixRead.off(file, chunk, text, facts, ready, picked.whole)
        if reads_kept and picked.whole and done.state == "laid" then
          check_memo.put(assert(memo), READS, read_key, ReadMemo.encode(made))
          facts[file] = nil
        end
      end
    end
  end
  -- A `--changed` run lays out only the named files, but its tree checks read every file's requires and early
  -- returns. Unnamed files reuse their memoized reads here, otherwise each test file is parsed again.
  local every = picked.every
  if reads_kept and every ~= nil and picked.whole then
    local named: mut {string: boolean} = {}
    for _, file in ipairs(files) do
      named[file] = true
    end
    for _, file in ipairs(every.files) do
      local source = if named[file] == true then nil else Fs.read(file) end
      if source ~= nil then
        local text = check_memo.get(assert(memo), READS, check_memo.key(read_salt, "tl", file .. "\0" .. source))
        local held = if text ~= nil then ReadMemo.decode(text, true) else nil end
        if held ~= nil then FixRead.take(file, source, held, nil, {}) end
      end
    end
  end
  if reads_kept then
    check_memo.finish(assert(memo), READS, not (picked.whole == true and picked.every == nil and #failures == 0 and not given.failed), true)
  end
  if kept ~= nil then
    laid.finish(kept, picked.whole == true and picked.every == nil and #failures == 0 and not given.failed)
  end
  if memo ~= nil then
    local _, _ = memo:close()
  end
  return {
    failures = failures, changed = changed, rewrote = rewrote, unlaid = unlaid, unlaid_diff = unlaid_diff, facts = facts,
    read_salt = if reads_kept then read_salt else nil end, ready = ready, parsed = parsed,
  }
end

--- Reports each error rewrite in `lines` made by a run. `cosmic check` makes no rewrites and only counts them for its
--- last line, because printing them before the errors makes them read as errors.
local function tell_rewrites(ctx: Fix, lines: {string})
  if ctx.checking == true then
    ctx.mendable = (ctx.mendable or 0) + #lines
    return
  end
  for _, line in ipairs(lines) do
    voice.say("rewrote " .. line)
  end
end

--- Lays out each Teal file ([`internal.build.fix.format`]) and keeps the parse data needed by later phases. A plain
--- run writes any file that is not laid out and lists it as changed. `cosmic check` writes nothing and fails on files
--- that are not laid out, listing them ([`internal.build.fix.laid`] describes what a laid-out file costs a later
--- run). A file the formatter refuses is never written and is reported with the reason as a failure in both a plain
--- run and a check. A file the parser rejects fails with the parser's message and its fix. The results join the run's
--- failures and changes ([`fix.read_teal`]).
local function lay_out_teal(ctx: Fix)
  local read = fix.read_teal({
    root = assert(ctx.root), files = assert(ctx.files), picked = assert(ctx.picked), checking = ctx.checking == true,
    own = ctx.standing ~= nil and assert(ctx.standing).own, failed = #assert(ctx.failures) > 0,
    landed = function(): Landed?
      return landed_of(ctx)
    end,
  })
  tell_rewrites(ctx, read.rewrote)
  local failures = copied(assert(ctx.failures))
  for _, line in ipairs(read.failures) do
    failures[#failures + 1] = line
  end
  local changed = copied(assert(ctx.changed))
  for _, file in ipairs(read.changed) do
    changed[#changed + 1] = file
  end
  ctx.unlaid = read.unlaid
  ctx.unlaid_diff = read.unlaid_diff
  ctx.failures = failures
  ctx.changed = changed
  ctx.facts = read.facts
  ctx.read_salt = read.read_salt
  ctx.ready = read.ready
end

--- Applies the error rewrites from `made` (the standalone check of `source` for `file`), reports and writes them,
--- lays out the result, and returns the recheck of what remains and an empty string. `cosmic check` only counts the
--- rewrites and returns `made` and an empty string. If the file cannot be written, returns `made` and the reason.
local function rewrite_alone(ctx: Fix, file: string, source: string, made: Alone.Made,
                             options: Alone.Options): Alone.Made, string
  if #(made.edits or {}) == 0 then return made, "" end
  local fixed = Rewrite.fixed(source, function(now: string): Alone.Made
    return Alone.checked(file, now, options, nil, nil, true)
  end, function(result: Alone.Made): {Rewrite.Edit}
    return result.edits or {}
  end, FixRewrites.ROUNDS)
  local checking = ctx.checking == true
  if not checking then
    local why = Put.over(file, source, Format.format(fixed.text, file).text or fixed.text)
    if why ~= "" then return made, why end
    local changed = copied(assert(ctx.changed))
    local listed = false
    for _, name in ipairs(changed) do
      if name == file then listed = true end
    end
    if not listed then changed[#changed + 1] = file end
    ctx.changed = changed
  end
  tell_rewrites(ctx, Rewrite.told(file, fixed.made))
  return if checking then made else fixed.checked end, ""
end

--- Checks each named file that is not a project input ([`fix.Chosen`]'s `alone`), because the build never reads those
--- files and [`find_unbuilt`] cannot vouch for them. Each file is checked on its own as in
--- `cosmic check --standalone` ([`Alone.lone`]), and a checker refusal fails the run like a tree finding. The log
--- notes that each file was checked alone. Any checker rewrites are written to the file as [`make_rewrites`] writes
--- them for a tree file.
local function check_alone(ctx: Fix)
  local named = assert(ctx.picked).alone
  if named == nil or #named == 0 then return end
  local root = assert(ctx.root)
  local failures: mut {string} = {}
  for _, line in ipairs(assert(ctx.failures)) do
    failures[#failures + 1] = line
  end
  local apart: mut {string: boolean} = {}
  local options, options_trouble = Alone.options()
  if options ~= nil then options.contracts = true end
  for _, file in ipairs(named) do
    -- A file that did not read or parse has failed already, in the same words.
    local failed = 0
    for i, line in ipairs(failures) do
      if String.starts_with(line, file .. ":") then failed = i end
    end
    local source, _ = Fs.read(file)
    if source == nil then
      -- The layout's own check said why already.
    elseif failed > 0 then
      -- What the checker says past the syntax errors goes under them.
      local made: Alone.Made? = nil
      if options ~= nil then
        made = Alone.checked(file, source, options, nil, nil, true)
      end
      local more = if made ~= nil then table.concat(made.lines, "\n") else "" end
      local at = more:find("\n" .. SourceParse.repaired_heading(file) .. "\n", 1, true)
      if at ~= nil then
        local said = assert(failures[failed]) .. more:sub(at)
        failures[failed] = said
      end
    elseif options == nil then
      failures[#failures + 1] = file .. ": not an input of the tree at " .. root .. " and not checked: " .. options_trouble
    else
      local made, unwritten = rewrite_alone(ctx, file, source, Alone.checked(file, source, options, nil, nil, true), options)
      local why = "not an input of the tree at " .. root .. ", checked alone"
      if made.code == nil then
        -- One failure for the file, its problems on lines of their own as the build's refusal lists them.
        local hint = ""
        for _, line in ipairs(made.lines) do
          if line:find("require_unknown", 1, true) then
            hint = "\n" .. voice.verb .. ": FAIL  a file checked alone sees only the cosmic modules and a sibling declaration file (`.d.tl`)"
          end
        end
        if unwritten ~= "" then hint = hint .. "\n" .. voice.verb .. ": FAIL  " .. unwritten end
        apart[file] = true
        failures[#failures + 1] = file .. ": " .. why .. ", and refused:\n" .. voice.verb .. ": FAIL  " ..
          table.concat(made.lines, "\n" .. voice.verb .. ": FAIL  ") .. hint
      else
        voice.say(file .. ": " .. why)
      end
    end
  end
  ctx.failures = failures
  ctx.apart_refused = apart
end

--- Fails the run with the build's own message if the build refuses the tree, because a PASS would imply a tree that
--- builds and `cosmic test` would then refuse it. Over the whole tree, the tree checks' projection reports the
--- checker's build; a narrower run builds the project here.
local function find_unbuilt(ctx: Fix)
  local picked = assert(ctx.picked)
  local unbuilt: string? = nil
  local fresh = false
  if not picked.whole then
    local built, why = rebuild.here(voice.verb, true)
    if not built then unbuilt = why end
    ctx.build_failed = not built
    fresh = built and rebuild.held() == ""
    -- A build that refused only files outside the tool (a scratch script at the root, another app) wrote the
    -- projection without them. The run fails for those files only if it names one of them, and reports why they were
    -- left out.
    local apart = rebuild.apart()
    if built and apart ~= "" then
      local root = assert(ctx.root)
      local refused: mut {string: boolean} = {}
      for _, file in ipairs(rebuild.refused()) do
        refused[file] = true
      end
      local named = false
      for _, file in ipairs(picked.files) do
        local under_root = under(root, file)
        if under_root ~= nil and refused[under_root] == true then named = true end
      end
      if named then
        unbuilt = apart
      else
        voice.say("note: the build left out files apart from the tool that it refused; this run names none of " ..
            "them, so it goes on without them (`cosmic check <file>` tells all of one):\n" .. refusals.bounded(apart, ""))
      end
    end
  end
  ctx.unbuilt = unbuilt
  ctx.unbuilt_files = if unbuilt ~= nil then rebuild.refused() else nil end
  ctx.fresh = fresh
end

--- When the build refuses a run over specific paths, writes the checker's error rewrites into the named Teal files
--- ([`internal.build.fix.rewrites`]), lays them out, and builds again. A file whose errors were all mechanical then
--- builds. Reports each rewrite; `cosmic check` writes nothing and reports what it would make. A whole-tree run
--- leaves rewrites to a run that names the files, because the tree checks build the whole tree rather than this
--- function.
local function make_rewrites(ctx: Fix)
  local picked = assert(ctx.picked)
  if ctx.unbuilt == nil or picked.whole then return end
  local root = assert(ctx.root)
  -- Only a file the build refused for what it holds has errors to rewrite. A run that names no refused file builds
  -- nothing more.
  local refused: mut {string: boolean} = {}
  for _, file in ipairs(rebuild.refused()) do
    refused[file] = true
  end
  local names: mut {string} = {}
  for _, file in ipairs(picked.files) do
    local named = under(root, file)
    if named ~= nil and refused[named] == true then names[#names + 1] = named end
  end
  if #names == 0 then return end
  local checking = ctx.checking == true
  local made = FixRewrites.make(root, assert(ctx.standing).own, names, checking, function(text: string, file: string): string?
    return Format.format(text, file).text
  end)
  tell_rewrites(ctx, made.told)
  for _, line in ipairs(made.notes) do
    voice.say(line)
  end
  local failures = copied(assert(ctx.failures))
  local told: mut {string: boolean} = {}
  for _, line in ipairs(failures) do
    told[line] = true
  end
  for _, line in ipairs(made.failures) do
    -- A link that is not laid out was reported when its layout was not written.
    if told[line] ~= true then failures[#failures + 1] = line end
  end
  ctx.failures = failures
  if #made.written == 0 then return end
  local changed = copied(assert(ctx.changed))
  local listed: mut {string: boolean} = {}
  for _, file in ipairs(changed) do
    listed[under(root, file) or file] = true
  end
  for _, file in ipairs(made.written) do
    if listed[file] ~= true then changed[#changed + 1] = file end
  end
  ctx.changed = changed
  find_unbuilt(ctx)
end

--- Applies `edit` to `file` in the tree at `root` and writes the result. Lists `file` in `changed` if its text
--- changed. Records a failure in `failures` if `file` cannot be read or written.
local function edit_marked(root: string, file: string, edit: function(text: string): string, changed: mut {string},
                           failures: mut {string})
  local path = root .. "/" .. file
  local text, read_trouble = Fs.read(path)
  if text == nil then
    local said = tostring(read_trouble)
    failures[#failures + 1] = said
    return
  end
  local edited = edit(text)
  if edited ~= text then
    local why = Put.over(path, text, edited)
    if why ~= "" then
      failures[#failures + 1] = why
    else
      changed[#changed + 1] = file
    end
  end
end

--- Returns `spots` grouped by file and the files in order.
local function spots_by_file(spots: {Markers.Spot}): {string: {Markers.Spot}}, {string}
  local by: mut {string: mut {Markers.Spot}} = {}
  local files: mut {string} = {}
  for _, spot in ipairs(spots) do
    local list = by[spot.file] or {}
    if by[spot.file] == nil then
      by[spot.file] = list
      files[#files + 1] = spot.file
    end
    list[#list + 1] = spot
  end
  table.sort(files)
  return by, files
end

--- Removes the stale markers in `sink` found by tree checks of the tree at `root`, and lists each written file in
--- `edited`.
local function mend_markers(root: string, sink: Ceilings.Sink, edited: mut {string}, failures: mut {string})
  local by, files = spots_by_file(sink.stale)
  for _, file in ipairs(files) do
    local spots = assert(by[file])
    edit_marked(root, file, function(text: string): string
      return Markers.without(text, file, spots)
    end, edited, failures)
  end
end

function fix.named_checks(root: string, standing: tree.Standing, named: {string: string}, mends: boolean,
                          fresh: boolean, edited: mut {string}, failures: mut {string}): {string}
  local sink: Ceilings.Sink = { unmarked = {}, stale = {}, mend = mends }
  local lines = tree_checks.named(root, standing, named, fresh, sink)
  if mends then mend_markers(root, sink, edited, failures) end
  return lines
end

--- Adds marker errors for `files` in cosmic's own tree to `findings`, according to which files may hold a marker
--- ([`internal.build.marked_files`]).
local function tell_marked(root: string, files: {string}, findings: mut {string})
  for _, file in ipairs(files) do
    local named = under(root, file)
    local source, _ = Fs.read(file)
    if named ~= nil and source ~= nil then
      for _, line in ipairs(MarkedFiles.refused((named:gsub("/+", "/")), source)) do
        findings[#findings + 1] = "markers: " .. line
      end
    end
  end
end

--- Returns a map from each path in `files` to its real path under `root` with no `..` left, which is the name the
--- whole tree's checks and their exemptions use. Omits any file outside `root`.
local function named_files_of(root: string, files: {string}): {string: string}
  local out: mut {string: string} = {}
  local resolved, _ = Fs.absolute(root)
  local real_root = resolved or root
  for _, file in ipairs(files) do
    local real, _ = Fs.absolute(file)
    local named = if real ~= nil then under(real_root, real) else nil end
    if named ~= nil then out[file] = named end
  end
  return out
end

--- Records the errors for the declaration files named by the run ([`tree_checks.project_declarations`]) in a project
--- that is not cosmic's own tree, after its build. Adds one failure for each file.
local function hold_project_declarations(ctx: Fix, root: string)
  local named: mut {string: boolean} = {}
  local files = assert(ctx.picked).files
  local real = named_files_of(root, files)
  for _, file in ipairs(files) do
    -- A link to a file outside the project is an input under the name it has in the project.
    local path = real[file] or under(root, file)
    if path ~= nil and String.ends_with(file, ".d.tl") then named[path] = true end
  end
  if next(named) == nil then return end
  local failures = copied(assert(ctx.failures))
  for _, lines in ipairs(tree_checks.project_declarations(root, named)) do
    failures[#failures + 1] = table.concat(lines, "\n" .. voice.verb .. ": FAIL  ")
  end
  ctx.failures = failures
end

--- Runs tree-level checks. Over the whole of cosmic's own tree, runs the checks that only the whole tree can settle
--- ([`tree_checks.whole`]) and removes the stale markers they find if the run mends. Over named paths in cosmic's own
--- tree, runs the checks that cost a few seconds ([`tree_checks.named`]) and removes the stale markers in those files
--- if the run mends. A finding belongs to the tree rather than a file, so it is counted separately. In any other
--- project, records the errors of its declaration files.
local function run_tree_checks(ctx: Fix)
  local picked = assert(ctx.picked)
  local root = assert(ctx.root)
  local findings: mut {string} = {}
  ctx.findings = findings
  local mends = ctx.checking ~= true
  local edited: mut {string} = {}
  local failures = copied(assert(ctx.failures))
  if picked.whole then
    local found = tree_checks.whole({ root = root, standing = assert(ctx.standing),
      mends = mends, started = ctx.started })
    for _, line in ipairs(found.lines) do
      findings[#findings + 1] = line
    end
    ctx.tree_unbuilt = found.unbuilt
    if mends then mend_markers(root, found.sink, edited, failures) end
  elseif assert(ctx.standing).own then
    if ctx.unbuilt == nil and #picked.files > 0 then
      for _, line in ipairs(fix.named_checks(root, assert(ctx.standing), named_files_of(root, picked.files), mends,
          ctx.fresh == true, edited, failures)) do
        findings[#findings + 1] = line
      end
    end
    -- Read after the stale markers are removed.
    tell_marked(root, picked.files, findings)
  end
  ctx.failures = failures
  if #edited > 0 then
    -- A file the run has changed already is listed once.
    local changed = copied(assert(ctx.changed))
    local listed: mut {string: boolean} = {}
    for _, file in ipairs(changed) do
      listed[under(root, file) or file] = true
    end
    for _, file in ipairs(edited) do
      if listed[file] ~= true then changed[#changed + 1] = file end
    end
    ctx.changed = changed
  end
  if not assert(ctx.standing).own and ctx.unbuilt == nil then
    hold_project_declarations(ctx, root)
  end
  local ci = ctx.ci
  if ci ~= nil then
    local found, passed = PinnedCi.finish(ci)
    for _, line in ipairs(found) do
      findings[#findings + 1] = line
    end
    if #found == 0 then
      for _, line in ipairs(passed) do
        log:say(line)
      end
    end
  end
end

--- Opens and prepares the memo in the build directory of the tree at `root` where [`fix.links`] stores each file's
--- verdict, and returns the handle and memo with its key salt. The salt combines the import closure of the
--- link-resolution code ([`check_memo.closure_salt`]) in the tree's projection, this module's own text, the
--- declarations of the program's globals (lang/prelude.d.tl and lang/stdlib.d.tl), and the running core
--- ([`tree_checks.core_digest`]). Links to standard values resolve against the running core's globals
--- ([`internal.build.link_resolve`]'s `standard`). Off CI, the core is named by those declarations alone, so a global
--- the core adds or drops behind the same declarations is seen by CI. Returns nil, nil if any input cannot be read or
--- the memo cannot be opened. Every file's links are then resolved.
local function link_memo(root: string): Sqlite.Handle?, fix.LinkMemo?
  local paths = build_paths.resolve(root)
  local projection, _ = Sqlite.open(paths.projection)
  if projection == nil then return nil, nil end
  local code, _ = check_memo.closure_salt(projection, { "internal.build.syntax_links", "internal.build.links", "internal.build.link_resolve",
    "internal.build.link_files", "internal.cosmic.link_text" }, "links 2")
  local _, _ = projection:close()
  local own, _ = Fs.read(root .. "/internal/build/fix/init.tl")
  local prelude, _ = Fs.read(root .. "/lang/prelude.d.tl")
  local stdlib, _ = Fs.read(root .. "/lang/stdlib.d.tl")
  -- The globals a link to a standard value resolves against are the running core's.
  local core, _ = tree_checks.core_digest()
  if code == nil or own == nil or prelude == nil or stdlib == nil or core == nil then
    return nil, nil
  end
  local memo, _ = Sqlite.open(paths.translate_check, { writable = true })
  if memo == nil then return nil, nil end
  local prepared, _ = check_memo.prepare(memo, "links")
  if not prepared then
    local _, _ = memo:close()
    return nil, nil
  end
  local salt = Hash.hex_sha256(code .. "\0" .. Hash.hex_sha256(own) .. "\0" .. Hash.hex_sha256(prelude) .. "\0" ..
      Hash.hex_sha256(stdlib) .. "\0" .. core)
  return memo, fix.link_memo_in(memo, salt)
end

--- Returns a lookup function that reads cached link facts for a Teal file from the read memo ([`lay_out_teal`]) by
--- `salt`, for the text the links read. Holding the parse of every file in a tree from layout to link checking takes
--- about 100 MB, and tree checks fork copies of the process between those stages, each of which would carry that
--- memory. Returns nil if the memo is not kept or does not open, and the lookup function returns nil for a file the
--- memo does not hold. The second result closes the memo if this function opened it. The read memo is a table in the
--- file [`link_memo`] opens. When `open` is given, it reuses that handle because a second handle would wait on its
--- writes forever.
local type Recall = function(file: string, source: string): links.Facts?
local function recall_reads(root: string, salt?: string, open?: Sqlite.Handle): Recall?, function()
  if salt == nil then return nil, function() end end
  local found: Sqlite.Handle? = open
  if found == nil then
    local opened, _ = Sqlite.open(build_paths.resolve(root).translate_check)
    found = opened
  end
  if found == nil then return nil, function() end end
  local db = found
  return function(file: string, source: string): links.Facts?
    local text = check_memo.peek(db, READS, check_memo.key(salt, "tl", file .. "\0" .. source))
    local read = if text ~= nil then ReadMemo.decode(text) else nil end
    if read == nil then return nil end
    return SyntaxLinks.facts_of(read.settled, source)
  end, function()
    if open == nil then
      local _, _ = db:close()
    end
  end
end

--- Checks or rewrites every link once the files are in the state the run leaves them. Link targets are read from the
--- project's databases, which are rebuilt first so a narrowed run sees the tree as it stands. Over the whole tree,
--- the tree checks just wrote those databases. `root`, [`rebuild.here`] and [`docs.databases`] use the working
--- directory, which a run started below the tree's root has already moved to that root ([`cmd/cosmic/tree_root.tl`]).
local function check_links(ctx: Fix)
  local c_files = assert(ctx.c_files)
  local ready = assert(ctx.ready)
  local root = assert(ctx.root)
  local picked = assert(ctx.picked)
  local every = assert(ctx.every)
  local files = assert(ctx.files)
  local changed = assert(ctx.changed)
  -- Files already listed as changed. A file rewritten for links is added only if it is not already listed.
  local listed: mut {string: boolean} = {}
  for _, file in ipairs(changed) do
    listed[file] = true
  end
  local own = assert(ctx.standing).own
  local linked: mut {string} = {}
  local groups: {{string}} = { files, c_files, picked.checked }
  -- A `--changed` run checks every file's links, but takes the verdict from the memo ([`link_memo`]) for each file
  -- whose text and answers are unchanged, as a whole-tree run does.
  if picked.every ~= nil then groups = { every.files, every.c_files, every.checked } end
  for _, group in ipairs(groups) do
    for _, file in ipairs(group) do
      linked[#linked + 1] = file
    end
  end
  local linked_out: fix.Linked
  local links_unbuilt: string? = nil
  do
    -- Rebuilds even if no build exists yet, so a link resolves the same way whether or not `cosmic test` ran first. A
    -- whole-tree run's tree checks have already built it, or report why it does not build.
    local tree_unbuilt = ctx.tree_unbuilt
    local function context(): fix.LinkSource
      return fix.link_context(root, own,
        function(verb: string): boolean, string
          if tree_unbuilt ~= nil then return false, tree_unbuilt.why end
          if picked.whole or ctx.fresh == true then return true, "" end
          return rebuild.here(verb, true)
        end,
        function(): docs.Sources return docs.databases() end,
        function(): {string}
          if picked.whole then
            return if tree_unbuilt ~= nil then tree_unbuilt.refused else {} end
          end
          return rebuild.refused()
        end)
    end
    local source = context()
    -- Already known if the run's own build failed. Link checking then withholds every write, whichever file is read
    -- first.
    local why = if tree_unbuilt ~= nil then tree_unbuilt.why elseif ctx.build_failed == true then ctx.unbuilt else nil end
    if why ~= nil then leave_why(source, why) end
    local memo: Sqlite.Handle? = nil
    local kept: fix.LinkMemo? = nil
    -- Only cosmic's own tree holds the link-resolution code that forms the salt, and only a projection built from the
    -- current tree describes that code. A whole-tree run's tree checks wrote the projection unless the tree did not
    -- build, and a narrowed run built it ([`find_unbuilt`]) unless that build failed. A narrowed run keeps the
    -- verdicts it did not ask for.
    local whole = picked.whole == true and picked.every == nil
    -- A `--changed` run is whole: its tree checks wrote the projection, and it checks every file's links.
    local fresh = tree_unbuilt == nil and (picked.whole == true or (picked.every == nil and ctx.unbuilt == nil))
    if ctx.checking == true and own and fresh then
      memo, kept = link_memo(root)
    end
    -- In a run that is not whole the context builds the projection, which a copy must not do.
    if kept ~= nil and picked.whole == true then
      local _ = fix.fan_links(linked, kept, function(): link_resolve.Context, Recall?
        local recall, _ = recall_reads(root, ctx.read_salt)
        return context().context, recall
      end)
    end
    local reads, close_reads = recall_reads(root, ctx.read_salt, memo)
    linked_out = fix.links(source.context, linked, if ctx.checking == true then "check" else "write" end, ctx.facts,
      kept, reads)
    close_reads()
    if memo ~= nil then
      check_memo.finish(memo, "links", not whole)
      local _, _ = memo:close()
    end
    source.close()
    local unbuilt = source.unbuilt
    -- A refusal from the build above or from the tree checks already fails the run.
    if unbuilt ~= nil and ctx.unbuilt == nil and tree_unbuilt == nil then
      links_unbuilt = "links: not rebuilt, resolved from the last build: " .. unbuilt
    end
  end
  -- Released once link checking finishes.
  local link_only: mut {string:boolean} = {}
  ctx.facts = {}
  ctx.link_only = link_only
  for _, file in ipairs(linked_out.rewritten) do
    -- The cached parse for notes is from the text before rewriting.
    ready[file] = nil
    if listed[file] ~= true then
      -- Linking was the file's only change.
      link_only[file] = true
      listed[file] = true
      changed[#changed + 1] = file
    end
  end
  ctx.linked_out = linked_out
  ctx.links_unbuilt = links_unbuilt
end

--- Prints the notes found by link checking and heuristics. A heuristic note points out what to look at. Only a note
--- on the standard library in a run of cosmic's own tree is a failure. The standard library earns no note against
--- itself, and a run over named paths fails on a standard-library note as the whole-tree check does. The notes
--- compare against every database the binary sees ([`Store.databases()`]).
local function say_notes(ctx: Fix)
  local files = assert(ctx.files)
  local ready = assert(ctx.ready)
  local linked_out = assert(ctx.linked_out)
  local root = assert(ctx.root)
  local picked = assert(ctx.picked)
  local findings = assert(ctx.findings)
  local own = ctx.standing ~= nil and assert(ctx.standing).own
  for _, line in ipairs(linked_out.notes) do
    voice.say("note  " .. line)
  end

  for _, line in ipairs(fix.notes(root, picked.noted or files, Store.databases(), ready)) do
    if fix.note_fails(root, line, own) then
      findings[#findings + 1] = "near: " .. line
    else
      voice.say("note  " .. line)
    end
  end
  if picked.whole then
    voice.say("tree checks: ran over the whole tree, " .. tostring(#findings) .. " found")
  end
end

--- Returns the file kinds in a run, such as "3 Teal + 2 Markdown files". A Markdown file and a Teal file are checked
--- alike but fixed differently. Files refused before their kind was known are included in the count, not here.
local function kind_list(picked: fix.Chosen): string
  local markdown, zig = 0, 0
  for _, file in ipairs(picked.checked) do
    if String.ends_with(file, ".zig") then
      zig = zig + 1
    else
      markdown = markdown + 1
    end
  end
  local counts = { #picked.files, #picked.c_files, #picked.flow_files, markdown, zig, #picked.templates }
  local names = { "Teal", "C", "YAML", "Markdown", "Zig", "template" }
  local parts: mut {string} = {}
  for i, name in ipairs(names) do
    local count = assert(counts[i], "a count for each kind named")
    if count > 0 then
      parts[#parts + 1] = tostring(count) .. " " .. name
    end
  end
  return table.concat(parts, " + ")
end

--- Returns the file count for a summary: "1 Teal file", "3 Teal + 2 Markdown files", or the bare count if refused
--- paths leave no kind to name.
local function files_said(ctx: Fix): string
  local picked = assert(ctx.picked)
  local kinds = kind_list(picked)
  if kinds == "" or #picked.refused > 0 then
    return plural.count(assert(ctx.counted), "file")
  end
  return kinds .. (if ctx.counted == 1 then " file" else " files" end)
end

--- Returns the cause shown in the summary of a run that the build refused: the first few refused files by name, or
--- else the first line of `why`.
local function unbuilt_cause(why: string, refused: {string}): string
  local files: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, file in ipairs(refused) do
    if seen[file] ~= true then
      seen[file] = true
      files[#files + 1] = file
    end
  end
  if #files == 0 then return why:match("^[^\n]*") or why end
  local shown: mut {string} = {}
  for i = 1, math.min(#files, 3) do
    shown[#shown + 1] = files[i]
  end
  local more = if #files > 3 then " and " .. tostring(#files - 3) .. " more" else "" end
  return table.concat(shown, ", ") .. more .. " refused; why above"
end

--- Says each failure, finding and change, as many as [`Findings.shown`] prints, then the summary. Returns the
--- exit code: 0 when nothing is left to fix.
local function report(ctx: Fix): integer
  local link_only = assert(ctx.link_only)
  local linked_out = assert(ctx.linked_out)
  local checking = ctx.checking
  local failures = assert(ctx.failures)
  local unlaid = assert(ctx.unlaid)
  local findings = assert(ctx.findings)
  local changed = assert(ctx.changed)
  local counted = assert(ctx.counted)
  local unbuilt = ctx.unbuilt
  local links_unbuilt = ctx.links_unbuilt
  local broken = linked_out.broken
  local would = linked_out.would
  local redefined = linked_out.redefined
  -- A file's own failure names the file as given (`./a.tl` or its full path), while the build names it relative to
  -- the tree root. Normalize to the tree-relative path for comparison.
  local root = assert(ctx.root)
  local function plain(line: string): string
    local bare = line:gsub("^%./([^:]*): %./", "%1: ")
    local file = bare:match("^[^:]+")
    local named = if file ~= nil then under(root, file) else nil end
    return if file ~= nil and named ~= nil and named ~= "" then named .. bare:sub(#file + 1) else bare end
  end
  -- Group lines of each kind into a section so that too many of one kind still leave room for the others.
  local sections: mut {string} = {}
  local section: mut {string} = {}
  local function add(line: string)
    section[#section + 1] = line
  end
  local function fail(line: string)
    add(voice.verb .. ": FAIL  " .. line)
  end
  local function ended()
    if #section > 0 then sections[#sections + 1] = table.concat(section, "\n") end
    section = {}
  end
  local failed: mut {string:boolean} = {}
  -- A person reads the failures: each line that names a place shows the source line under it.
  local function read(named: string): string?
    local text, _ = Fs.read(named)
    return text
  end
  for _, line in ipairs(failures) do
    for one in (line .. "\n"):gmatch("(.-)\n") do
      failed[plain(one)] = true
    end
    fail(ErrorRender.annotated(line, read))
  end
  ended()
  -- Files refused by the build, from the locations named in its refusal and those refused separately.
  local refused: mut {string:boolean} = {}
  for file in pairs(ctx.apart_refused or {}) do
    refused[(file:gsub("^%./", ""))] = true
  end
  for line in ((unbuilt or "") .. "\n"):gmatch("(.-)\n") do
    local file = line:match("^%.?/?([^:]+%.tl):")
    if file ~= nil then refused[file] = true end
  end
  local unlaid_diff = ctx.unlaid_diff or {}
  for _, file in ipairs(unlaid) do
    if refused[(file:gsub("^%./", ""))] == true then
      -- Fix the file's errors first, because a layout diff beside them would show lines that will change.
      fail(fix.unlaid_and_refused(file))
    else
      fail("not laid out  " .. file)
      local diff = unlaid_diff[file]
      if diff ~= nil then add(diff) end
    end
  end
  ended()
  -- The count of files held out by refusals is always printed, even if some refusals are omitted.
  local closings: mut {string} = {}
  for _, line in ipairs(findings) do
    local parts = refusals.parted(line)
    fail(ErrorRender.annotated(parts.roots, read))
    if parts.closing ~= "" then closings[#closings + 1] = parts.closing end
  end
  ended()
  -- A file that does not parse is refused by its own check and by the
  -- build in the same words: the line is said once. The build's refusal
  -- comes before the links, whose failures it may be the cause of.
  if unbuilt ~= nil and failed[plain(unbuilt)] ~= true then
    -- The checker's refusal lists every refused file, one per line. That includes any file the parser could not read,
    -- which the file's own check already reported.
    local rest = ""
    for line in (unbuilt .. "\n"):gmatch("(.-)\n") do
      if failed[plain(line)] ~= true then
        if rest ~= "" then rest = rest .. "\n" end
        rest = rest .. line
      end
    end
    local parts = refusals.parted(rest)
    if parts.roots ~= "" then fail(ErrorRender.annotated(parts.roots, read)) end
    if parts.closing ~= "" then closings[#closings + 1] = parts.closing end
  end
  ended()
  for _, closing in ipairs(closings) do
    add(voice.verb .. ": " .. closing)
  end
  ended()
  for _, line in ipairs(broken) do
    fail(line)
  end
  for _, line in ipairs(would) do
    fail(line)
  end
  for _, line in ipairs(redefined) do
    fail(line)
  end
  if links_unbuilt ~= nil then
    fail(links_unbuilt)
  end
  ended()
  local linked = link_only
  -- A laid-out file that the build refused is not fixed. Its layout is sound regardless of its types
  -- (internal.build.fix.equiv), so it is written, but printing "fixed" beside its refusal makes the refusal look
  -- resolved.
  local laid_refused = 0
  for _, file in ipairs(changed) do
    if refused[(file:gsub("^%./", ""))] == true then
      laid_refused = laid_refused + 1
      add(voice.verb .. ": " .. (if checking == true then "would lay out  " else "laid out  " end) .. file ..
          "; it does not check (above)")
    else
      add(voice.verb .. ": " .. (if checking == true then "would fix  " else "fixed  " end) .. file ..
          (if linked[file] == true then " (links)" else "" end))
    end
  end
  ended()
  local directory, _ = build_paths.optional(root)
  local shown = Findings.shown(sections, if directory == nil then "" else build_paths.under(directory).findings end)
  for _, text in ipairs(shown.sections) do
    if text ~= "" then log:say(TerminalText.lines(text)) end
  end
  if shown.rest ~= nil then voice.say(shown.rest) end
  if #failures > 0 or #unlaid > 0 or #findings > 0 or #broken > 0 or #would > 0 or #redefined > 0 or
      unbuilt ~= nil or links_unbuilt ~= nil then
    local said: mut {string} = {}
    if #failures > 0 then
      said[#said + 1] = tostring(#failures) .. " of " .. plural.count(counted, "file") .. " refused"
    end
    local mendable = ctx.mendable or 0
    if mendable > 0 then
      said[#said + 1] = "`cosmic fix <paths>` mends errors here, with " .. plural.count(mendable, "edit")
    end
    if #unlaid > 0 then
      said[#said + 1] = plural.count(#unlaid, "Teal file") .. (if #unlaid == 1 then " is" else " are" end) ..
        " not laid out (`cosmic fix <paths>` lays them out)"
    end
    if #findings > 0 then
      said[#said + 1] = tostring(#findings) .. " found by the tree checks"
    end
    if #broken > 0 then
      said[#said + 1] = plural.count(#broken, "link") .. " not resolving"
    end
    if #would > 0 then
      said[#said + 1] = plural.count(#would, "plain reference") ..
        " to link (`cosmic fix` links them)"
    end
    if #redefined > 0 then
      said[#said + 1] = plural.count(#redefined, "Markdown file") ..
        " whose definitions to rewrite (`cosmic fix` rewrites them)"
    end
    if unbuilt ~= nil then
      said[#said + 1] = "the tree not building (" .. unbuilt_cause(unbuilt, ctx.unbuilt_files or {}) .. ")"
    end
    if laid_refused > 0 then
      said[#said + 1] = plural.count(laid_refused, "file") .. (if checking == true then " to lay out" else " laid out" end) ..
        " that the build refused"
    end
    if links_unbuilt ~= nil then
      said[#said + 1] = "the links' build failing"
    end
    voice.summary(table.concat(said, ", ") .. ", " .. clock.took(ctx.started))
    return if assert(ctx.picked).missing == true then 5 else 1 end
  end
  if checking == true and #changed > 0 then
    voice.summary(tostring(#changed) .. " of " .. plural.count(counted, "file") .. " to fix, " ..
        clock.took(ctx.started) .. "; `cosmic fix` rewrites them in place")
    return 1
  end
  voice.summary(files_said(ctx) .. ", " .. tostring(#changed) ..
      (if checking == true then " to fix, " else " fixed, " end) .. clock.took(ctx.started))
  return 0
end

--- Returns the verdict key for a `check` run over the whole of cosmic's own tree ([`internal.build.fix.verdict`]),
--- read when the run starts and again when it passes. Returns nil for any other run, or if the key cannot be read.
local function whole_key(ctx: Fix): string?
  if ctx.checking ~= true or ctx.rename ~= nil or ctx.changes_only == true then return nil end
  local paths = assert(ctx.paths)
  if #paths > 1 or (#paths == 1 and paths[1] ~= ".") then return nil end
  local environment = Env.all()
  if Verdict.off(environment) then return nil end
  local root = assert(ctx.root)
  local standing, _ = tree.standing(root)
  if standing == nil or not standing.own then return nil end
  local tool, _ = Proc.executable()
  if tool == nil then return nil end
  local git = ignored.answer(root)
  local key, _ = Verdict.key({ root = root, argv = ctx.argv, environment = environment, tool = tool, git = git })
  return key
end

--- Returns the path in the build directory of the tree at `root` where keys of passing runs are stored.
local function verdicts_path(root: string): string
  return build_paths.resolve(root).directory .. "/fix-verdicts"
end

--- Returns a callback that prints on stderr when each stage of a whole-tree run begins, and how long the previous
--- stage took if it took 3 s or more. This keeps a cold run, whose first stages take minutes, from going silent (the
--- tree checks report their own stages, [`internal.build.tree_checks`]). Passing nil ends the running stage and
--- begins no new one. A run over named paths prints nothing. A `--changed` run prints stages because it can read and
--- lay out every file and resolves every file's links.
local function stages(ctx: Fix): function(name: string?)
  local whole = assert(ctx.picked).whole
  local record Running
    mut name: string?
    mut began: integer
  end
  local running: Running = { name = nil, began = ctx.started }
  return function(name: string?)
    if not whole then return end
    local now = Clock.monotonic_ns()
    local ran = running.name
    if ran ~= nil and now - running.began >= 3000000000 then
      voice.summary(ran .. ": " .. tostring((now - running.began) // 1000000000) .. " s")
    end
    running.name, running.began = name, now
    if name ~= nil then
      voice.summary(name .. ", " .. progress.elapsed(now - ctx.started) .. " in")
    end
  end
end

--- Runs `cosmic fix [path...]`, or `cosmic check [path...]` when `checking` is true. Each phase above does one part
--- in order, and the first to return an exit code ends the run. `asked` is what the command line asks. When
--- `checking` is true, the run writes nothing and fails on anything a fix would write. Returns the exit code: 0 when
--- nothing is left to fix.
local function fix_verb(asked: fix.Asked, checking: boolean): integer
  voice.verb = if checking then "check" else "fix" end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    log:complain(tostring(root_trouble))
    return 5
  end
  local ctx: Fix = { argv = asked.argv, checking = checking, started = Clock.monotonic_ns(), paths = asked.paths,
    changes_only = asked.changed, rename = asked.rename, root = root }
  -- In cosmic's own tree, the rules belong to the tree. A tool older than the tree would check with the old rules and
  -- say nothing, so it rebuilds itself first and re-enters this command line.
  local code = reboot.stale_exit(asked.argv)
  if code ~= nil then return code end
  -- If a whole-tree run reads the same inputs as a passing run, it produces the same result
  -- ([`internal.build.fix.verdict`]).
  local key = whole_key(ctx)
  if key ~= nil and Verdict.held(verdicts_path(assert(ctx.root)), key) then
    voice.summary("the whole tree, as a run that passed read it (" .. key:sub(1, 12) ..
        "), 0 to fix, " .. clock.took(ctx.started) .. "; COSMIC_FIX_VERDICT=0 checks it again")
    return 0
  end
  code = choose_files(ctx)
  if code ~= nil then return code end
  if ctx.rename ~= nil then
    code = rename_first(ctx)
    if code ~= nil then return code end
    -- With no paths given, lay out and check only the files the rename wrote, not the whole tree. In cosmic's own
    -- tree this takes seconds instead of minutes of tree-wide checks. Include the files the rename wrote and each
    -- Teal file that loads the module with `require`, where a use `cosmic uses` missed could hide. Building those
    -- files reports any remaining use.
    local renamed = ctx.renamed
    if renamed ~= nil and #renamed > 0 and #assert(ctx.paths) == 0 and ctx.changes_only ~= true then
      local Rename = require("internal.build.fix.rename")
      local module = assert(ctx.renamed_module)
      local seen: mut {string: boolean} = {}
      local paths: mut {string} = {}
      for _, file in ipairs(renamed) do
        seen[file] = true
        paths[#paths + 1] = root .. "/" .. file
      end
      for _, file in ipairs(assert(ctx.picked).files) do
        if seen[file] == nil then
          local source, _ = Fs.read(root .. "/" .. file)
          if source ~= nil and Rename.binds(source, module) then
            seen[file] = true
            paths[#paths + 1] = root .. "/" .. file
          end
        end
      end
      ctx.paths = paths
      code = go_on_rebuilt(ctx, paths)
      if code ~= nil then return code end
      code = choose_files(ctx)
      if code ~= nil then return code end
    else
      code = go_on_rebuilt(ctx, {})
      if code ~= nil then return code end
      -- A run that the rename did not narrow covers the same files as a run without a rename.
      start_projects(ctx)
    end
  end
  -- Only a run over all of cosmic's tree makes the memoed checks worth sharing. A run that cannot share runs them
  -- itself.
  if assert(ctx.picked).whole and assert(ctx.standing).own then
    local _, _ = tree_checks.share_checks()
  end
  -- A narrowed run holds no write lock on the memo while checking, so it never waits for or blocks a concurrent
  -- whole-tree run. Its rows are written at the end of each kind, or dropped if the memo is busy.
  check_memo.buffer_writes(not (assert(ctx.picked).whole and assert(ctx.picked).every == nil))
  start_tally(ctx)
  local stage = stages(ctx)
  local phase <close> = Clock.phase("fix: C")
  stage("laying out the C files and templates")
  lay_out_c(ctx)
  check_templates(ctx)
  phase:next("fix: Teal read")
  stage("reading and laying out the Teal files")
  lay_out_teal(ctx)
  phase:next("fix: Teal built")
  stage(nil)
  check_alone(ctx)
  find_unbuilt(ctx)
  make_rewrites(ctx)
  run_tree_checks(ctx)
  phase:next("fix: links")
  stage("resolving the links")
  check_links(ctx)
  stage(nil)
  phase:next("fix: report")
  say_notes(ctx)
  code = report(ctx)
  -- Keep the verdict only if nothing changed while the run read the tree.
  if code == 0 and key ~= nil and whole_key(ctx) == key then
    local _, _ = Verdict.keep(verdicts_path(assert(ctx.root)), key)
  end
  return code
end

--- Runs [`fix_verb`] under Lua's generational collector, then restores Lua's default incremental collector. A run
--- keeps [`links.Facts`] for every file from parsing to the end while rebuilding the tree. The incremental collector
--- traverses all of those facts on each cycle, which costs a whole-tree run more than the rest of link checking.
local function collected(asked: fix.Asked, checking: boolean): integer
  collectgarbage("generational")
  local code = fix_verb(asked, checking)
  collectgarbage("incremental")
  return code
end

function fix.run(asked: fix.Asked): integer
  return collected(asked, false)
end

function fix.check(asked: fix.Asked): integer
  return collected(asked, true)
end

--- Formats `source` (the contents of file `name`) with [`internal.build.fix.format`]'s `format`.
function fix.format_text(source: string, name: string): Format.Result
  return Format.format(source, name)
end

function fix.format_file(file: string, source: string)
  if identity.is_static(file) then return end
  local text = Format.format(source, file).text
  if text ~= nil and text ~= source then local _ = Put.over(file, source, text) end
end

return fix
