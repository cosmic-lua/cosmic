--- `cosmic fix`: check a tree's Teal, C, YAML, Markdown and Zig, and write back what it can set right.
---
--- It reads each Teal file with the new checker's parser ([`internal.build.syntax_node`]), as written, and holds it to what the
--- verb checks of a file: that it parses, that its links resolve ([`internal.build.syntax_links`]) and that no function of it
--- repeats one the standard library has ([`internal.build.fix.near`], read off its doc comments by [`internal.build.syntax_analyzer`]). It
--- lays Teal out with [`internal.build.fix.format`]: a file it refuses (a syntax error, a layout that is not the same file or not a
--- fixed point) is never written, and is told with its reason. A file whose every syntax error has a fix that is a
--- respelling ([`Parser.Repair`]) is written with those fixes.
---
--- The verb takes paths to narrow it, defaults to the whole tree in the working directory, and writes what it fixes,
--- which is the layout of Teal, the links it makes of plain code spans, the layout of C and of YAML in flow style.
--- `cosmic check` writes nothing and reports what it would have changed, which is what a gate runs; it fails on a Teal file
--- that is not laid out and on one the formatter refuses.
---
--- A second run changes nothing the first did not. CI's format-check step runs `cosmic check .` over the whole
--- tree.
---
--- A run over the whole of cosmic's own tree (or `--changed`) also checks `ci/`, the CI driver, on the pinned release it
--- runs on, from a copy staged as CI runs it, beside its own checks ([`internal.build.fix.pinned_ci`]).
---
--- It also lays out YAML in flow style ([`internal.build.flow`]): a file it is named, and, in cosmic's own tree, the files under
--- `.github/` (the workflows and actions) when a directory covering them is named. A file in block style is refused when
--- named and passed over otherwise. A file that cannot be read ends the run.
---
--- In cosmic's own tree it also covers the tree's C. Every C file is written back in the layout `internal.build.c` holds. Every
--- `.c` file is then compiled to its syntax tree and held to the rules `internal.build.c` holds; a finding refuses the file and is
--- fixed by hand. A header is held to the rules through the files that include it.
---
--- When it covers every Teal source of cosmic's own tree (`cosmic check .`, as CI runs it), it also builds the
--- tree's projection with the new checker and holds it to the checks only the whole tree can settle
--- ([`internal.build.tree_checks`]), and that every public example and user-guide example compiles as shown, alone
--- ([`internal.build.example_checks`]). A tree that does not build fails, since the checks need its projection, and a note on the
--- standard library fails the run instead of being a note. A run over some paths of cosmic's own tree makes the few of
--- these that cost it seconds -- the doc references, the public and rendered docs of the Teal files named, and the docs searches -- and holds their
--- markers to the merge base.
---
--- `--changed` names the paths that changed since the whole tree passed
--- (`cosmic check --changed $(git diff --name-only main)`): it checks only those, yet reports as a run over the whole
--- tree would, making every check that spans files over all of it ([`fix.narrowed`]). Where a path named is part of what
--- checks each file alone (the C rules, the readers of Teal), it covers the whole tree, and says why. A branch's CI runs it
--- in place of the whole tree's check; main's push still runs that.
---
--- In any project it also holds the links in comments and Markdown to resolving ([`internal.build.links`]): each Teal and C file it
--- covers, and each Markdown and Zig file, whose layout it never changes. A plain code span that would link to one thing
--- is made a link ([`internal.build.links`]'s `rewrite`), and a Markdown file's definitions are rewritten to match; `cosmic check` is
--- the dry run, and fails on one it would link. A path the tree's own `.gitignore` files ignore ([`internal.build.fix.ignored`]),
--- and anything under a `node_modules/`, is not covered, and no link names it; where git cannot say (no git, no
--- repository) only `node_modules/` is.

local build_paths = require("internal.build.paths")
local check_memo = require("internal.build.check_memo")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local identity = require("internal.build.identity")
local c_check = require("internal.build.c")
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
local Landed = require("internal.build.landed")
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
local ErrorRender = require("internal.build.error_render")
local Findings = require("internal.build.findings")
local SourceParse = require("internal.build.source_parse")
local Declarations = require("lang.declarations")
local SyntaxLinks = require("internal.build.syntax_links")
local SyntaxNode = require("internal.build.syntax_node")
local reboot = require("internal.build.reboot")
local rebuild = require("internal.build.rebuild")
local Pipeline = require("internal.build.pipeline")
local template = require("cosmic.template")
local tree = require("internal.build.tree")
local tree_checks = require("internal.build.tree_checks")
local Ceilings = require("internal.build.ceilings")
local CeilingsBase = require("internal.build.ceilings_base")
local Verdict = require("internal.build.fix.verdict")
local Proc = require("cosmic.proc")
local Markers = require("internal.build.markers")
local Env = require("cosmic.env")
local Sqlite = require("cosmic.sqlite")
local TerminalText = require("internal.build.terminal_text")

local logger = require("internal.build.logger")
local progress = require("internal.build.progress")
local log = logger.log
local plural = require("internal.build.plural")
local voice = require("internal.build.fix_voice")

--- The notices told so far. `line` is [`ignored.of`]'s and names the root, so a repository is told once, whichever layer
--- asked, and another one (a language server holds several) is told in its turn.
local told_ignored: mut {string: boolean} = {}

--- Tells `line` unless it was told already.
local function ignored_notice(line: string)
  if told_ignored[line] == true then return end
  told_ignored[line] = true
  voice.say(line)
end

local record fix
  --- What a run is asked, as its verb read it of the command line.
  record Asked
    --- The whole line, the verb at slot 1, which a stale tool runs again once it is rebuilt.
    argv: {string}
    --- The files and directories named, none of them empty.
    paths: {string}
    --- Whether the files that changed since the whole tree passed are all it lays out (`--changed`).
    changed: boolean
    --- The `Old=new` of `--rename`.
    rename?: string
  end

  --- Runs `cosmic check` on what `asked` holds and returns its exit status ([`cmd/cosmic/check.tl`] registers it).
  check: function(asked: fix.Asked): integer
  --- Runs `cosmic fix` on what `asked` holds and returns its exit status ([`cmd/cosmic/fix.tl`] registers it).
  run: function(asked: fix.Asked): integer
  --- [`internal.build.fix.format`]'s `format`, as [`format_text`], the way in for what is not inside `internal/build/fix/`, such as the language server's
  --- formatting ([`internal.build.lsp.session`]).
  format_text: function(source: string, name: string): Format.Result
  --- Lays out the Teal file `file`, which holds `source`, on its own. A file the formatter refuses, one that cannot be
  --- written, a link and a static asset stay as they are.
  format_file: function(file: string, source: string)
  --- Whether `line`, a note of [`fix.notes`] in the tree at `root`, fails the run: a note on the standard library
  --- does in cosmic's own tree (`own`), whatever paths the run covers, as the whole tree's check fails on it; any
  --- other note is told and passes.
  note_fails: function(root: string, line: string, own: boolean): boolean

  --- What [`fix.read_teal`] is given: the run's root, its Teal files, the files chosen, whether it only checks, and
  --- whether the tree is cosmic's own.
  record TealGiven
    root: string
    files: {string}
    picked: Chosen
    checking: boolean
    own: boolean
    --- Whether the run failed before the Teal: then its memos drop nothing they did not use, as a run that fails keeps
    --- what a later run may still ask.
    failed: boolean
    --- What main's checks passed ([`Landed.at`]), asked in a run over the whole of cosmic's own tree; nil asks nothing.
    landed?: function(): Landed?
  end

  --- What the summary of a check says where `cosmic fix` rewrites one or more of the errors it found ([`lang.rewrite`]).
  --- It gives no number: a rewrite may bare the next error, and the checker tells one error of an expression at a time.
  MENDS: string

  --- What [`fix.read_teal`] found.
  record TealRead
    --- Why each file that could not be read, parsed or laid out was not.
    failures: {string}
    --- The files it wrote, or would write.
    changed: {string}
    --- Each fix of a syntax error it wrote, or would write.
    rewrote: {string}
    --- The files not laid out, and what laying each out changes, as a unified diff ([`fix.layout_diff`]).
    unlaid: {string}
    unlaid_diff: {string: string}
    --- What the links read of a file whose read the read memo does not keep; the links read the others back from the
    --- memo, by `read_salt`, nil where it keeps none.
    facts: {string: links.Facts}
    read_salt?: string
    ready: {string: {near.Candidate}}
    --- How many files it parsed: none of a tree whose files the read memo and the layout memo hold.
    parsed: integer
  end

  --- What the tree checks of a run over some paths of cosmic's own tree at `root` find ([`tree_checks.named`]) of the files
  --- `named`, each to its path under `root`. Where the run `mends`, their stale markers are removed and not told: each
  --- file written is listed in `edited`, and each that could not be in `failures`.
  named_checks: function(root: string, standing: tree.Standing, named: {string: string}, mends: boolean,
    fresh: boolean, edited: mut {string}, failures: mut {string}): {string}

  --- Reads and lays out the Teal files of a run, writing each not laid out unless it only checks. A run over the whole
  --- tree keeps what it read off each file laid out as it stands in the read memo, so the next parses only the files
  --- whose text moved and those that do not parse.
  read_teal: function(given: TealGiven): TealRead
  --- The files one invocation covers, and the named paths it will not
  --- take: one that is not there, and one that is not a source the verb
  --- handles. A refused path is carried here rather than ending the verb,
  --- so it is reported and counted like any other refused file and the
  --- run still ends in the verb's summary.
  --- What `links` found: each link that does not resolve, notes on
  --- what it could not check, each plain span that would be linked
  --- ([`internal.build.links`]'s `rewrite`), and each file it linked spans in.
  --- Where [`fix.links`] keeps each file's verdict, so that a check of a file whose text has not changed, and whose
  --- links are given the same answers, resolves none of them ([`link_resolve.answer`]): how a verdict is looked up and
  --- kept in the memo ([`internal.build.check_memo`], kind `links`), and the salt of its keys.
  record LinkMemo
    get: function(key: string): string?
    put: function(key: string, value: string)
    salt: string
  end

  --- The verdicts kept in the check memo `db`, by keys of `salt`.
  link_memo_in: function(db: Sqlite.Handle, salt: string): LinkMemo

  record Linked
    broken: {string}
    notes: {string}
    would: {string}
    --- Each Markdown file whose block of definitions would change.
    redefined: {string}
    rewritten: {string}
  end

  --- How laying out a Teal file ended ([`fix.lay_out_source`]): `laid` it was laid out already, `unlaid` it is not and a
  --- check wrote nothing, `written` it is now, `refused` the formatter or the parse of its layout refused it and nothing
  --- was written, `unwritten` it could not be written ([`internal.build.fix.put`]).
  enum LaidState
    "laid"
    "unlaid"
    "written"
    "refused"
    "unwritten"
  end

  --- What laying out a Teal file left of it.
  record Laid
    state: LaidState
    --- What the file holds now, and its parse.
    text: string
    chunk: Ast.Chunk
    --- For the states that wrote nothing and are no layout (all but `laid`, `unlaid` and `written`), why.
    why: string
    --- For `unlaid`, the layout the file would have.
    would?: string
  end

  --- Where links' names are read, and how to close what that opened.
  record LinkSource
    context: link_resolve.Context
    close: function()
    --- Why the build made to resolve a link failed, once one has: the
    --- links then resolved against the last build, and the run fails.
    mut unbuilt?: string
  end

  record Chosen
    files: {string}
    --- The C files, which only cosmic's own tree has checked.
    c_files: {string}
    --- The YAML files in flow style, laid out by [`internal.build.flow`].
    flow_files: {string}
    --- The Markdown and Zig files, whose links are checked and which
    --- are never rewritten.
    checked: {string}
    refused: {string}
    --- Whether a path the line names cannot be read: the run then could not do what was asked, and exits 5.
    missing?: boolean
    --- The templates (`.tmpl`), which are parsed and never rewritten:
    --- a template has no layout.
    templates: {string}
    --- Whether `files` are every Teal source of cosmic's own tree, as
    --- `cosmic check .` covers it: only then does the run hold
    --- the tree to [`internal.build.tree_checks`]. A run of `--changed` is whole
    --- too ([`fix.narrowed`]).
    whole: boolean
    --- The named Teal files, in `files` too, that are no input of the project at the root ([`internal.build.identity`]'s
    --- `is_input`: under `bin/`, `vendor/`, a hidden directory, outside the root): the build never reads them, so
    --- [`fix.chosen`] sets them apart for a check of their own, as `cosmic --standalone` makes one. In cosmic's own
    --- tree only a file outside it is one; nil is none.
    alone?: {string}
    --- For a run of `--changed`, everything a run over the whole tree
    --- covers, which the checks spanning files still cover: the asserts
    --- the build refuses and the links; nil for any other run.
    every?: Chosen
    --- For a run of `--changed`, the Teal files whose notes it reads
    --- ([`fix.notes`]), where these are not `files`.
    noted?: {string}
    --- For a run of `--changed` that lays out the whole tree after all,
    --- why: a path named that is part of what checks each file alone.
    widened?: string
    --- For a run of `--changed` that lays out every C file and only the
    --- other files named, why: a path named that is part of what checks
    --- C files alone ([`fix.narrowed`]).
    c_widened?: string
  end
end

--- What is never a file to fix: the build's own output, the upstream
--- sources and the records that patch them, the C core, the one shell
--- script that fetches zig, a project's static assets (and a program's own,
--- under `cmd/<name>/static/`: [`skip`]), and anything hidden.
local not_source: {string:boolean} = {
  ["o"] = true,
  ["static"] = true,
  ["vendor"] = true,
  ["patch"] = true,
  ["bin"] = true,
  ["core"] = true,
}

--- The Teal file `path` as one name however it is spelled: its directory made absolute, its own name kept, so that a link
--- stays itself and is not what it points at.
local function named_as(path: string): string
  local parent, _ = Fs.absolute(Fs.dirname(path))
  if parent == nil then return path end
  return parent .. "/" .. Fs.basename(path)
end

--- Whether `path` lies in a checkout of cosmic: a directory above it holds `core/` and [`internal/build/importer.tl`], as cosmic's
--- own tree does.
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

--- Whether the Teal file `path`, named in a project at `root`, is to be checked alone, as it is no input of that project's
--- build: outside it, under a directory identity never takes ([`identity.is_input`]), or under a hidden one. The path is
--- judged as named ([`named_as`]): a link inside the build to a file under `bin/` is the build's, which reads it.
local function checked_alone(root: string, own: boolean, path: string): boolean
  -- TODO: once `fix` can check a file of cosmic's own tree that is no input of it (`eval/`, which is a project of its own, and
  -- `lang/*.d.tl`) in the project that reads it, ask the rest of this (hidden, `is_input`) of cosmic's own tree too.
  local top, _ = Fs.absolute(root)
  if top == nil then return false end
  local relative, _ = Fs.relative(named_as(path), top)
  -- Outside the root, which [`Fs.relative`] says by returning nil and a Failure: in cosmic's own tree too, a file there
  -- is checked alone, not only laid out, unless it is a file of another checkout of cosmic, whose modules a check alone
  -- cannot see.
  if relative == nil or relative == ".." or relative:sub(1, 3) == "../" then
    return not own or not in_a_checkout(named_as(path))
  end
  if own then return false end
  for part in relative:gmatch("[^/]+") do
    if part:sub(1, 1) == "." then return true end
  end
  return not identity.is_input(relative, false)
end

--- The fixture of forms the new grammar refuses on purpose (a project written in them is refused in the new checker's words,
--- [`internal.build.project_grammar_tool_test`]): never a file to read.
local refused_on_purpose <const>: string = "testdata/projects/fork_only"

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

--- Every Teal source under `root`, as paths relative to it. Declaration files count: their links and notes are read like
--- any other source's. Returns nil and what went wrong where the tree
--- cannot be read.
local function sources(root: string): {string}?, string
  local files, trouble = Fs.walk(root, { skip = skip })
  if files == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if String.ends_with(file, ".tl") then
      out[#out + 1] = file
    end
  end
  return out, ""
end

--- Every template under `root`, as paths relative to it, but those under
--- a `testdata/` directory, which the build never makes a module of
--- ([`internal.build.derivation`]) and a test may keep broken on purpose.
local function template_sources(root: string): {string}?, string
  local files, trouble = Fs.walk(root, { skip = skip })
  if files == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if String.ends_with(file, ".tmpl") and file:sub(1, 9) ~= "testdata/" and
        file:find("/testdata/", 1, true) == nil then
      out[#out + 1] = file
    end
  end
  return out, ""
end

--- Whether `path` is a file whose links are checked and nothing more.
local function check_only(path: string): boolean
  return String.ends_with(path, ".md") or String.ends_with(path, ".zig")
end

--- Every file under `root` whose links are checked and that is not
--- laid out, as paths relative to it: each Markdown and Zig file the
--- walk for links finds ([`link_files.walk`]), and the core's Teal,
--- which a narrower run names as it names any other. The core's C is
--- checked apart.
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

--- Whether `files`, however each was named, hold every Teal source
--- under `root`.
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

--- Whether `file` is named as YAML.
local function is_yaml(file: string): boolean
  return String.ends_with(file, ".yml") or String.ends_with(file, ".yaml")
end

--- The flow-style YAML files `dir` covers, as paths relative to it. For
--- the tree's root these are the files under its `.github/`. For that
--- `.github/` or a directory under it, they are the files under `dir`.
--- For any other directory there are none, since the walk of the tree
--- passes over a `.github/` anywhere else. A file that cannot be read
--- is a failure, not passed over.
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

--- The files one invocation covers: whatever paths were named, or the
--- whole tree when none were.
---
--- One stat says what a named path is first: a path with nothing at it
--- is reported missing rather than judged on its suffix, which would
--- report `nosuchdir/` with a remark about Teal. A directory is walked
--- for its Teal sources (and, in cosmic's own tree, C and flow-style
--- YAML). A named file is taken at its word by its suffix, so one that
--- is none of those is refused here, not sent to the parser to come
--- back as a syntax error.
---
--- Only a failure to walk a directory fails outright. Any other path
--- the verb will not take is one refusal among those named. `root` is the
--- tree to cover when no path was named. `paths` are the paths named on
--- the command line. `standing` is what `root` is to the running tool
--- ([`tree.standing`]).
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
      local found, c_trouble = c_check.sources(root)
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
  --- Whether the real path `real` is a static directory of the project or under one: `static/`, or a program's own
  --- `cmd/<name>/static/` ([`identity.is_static`]).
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
        local c_under, c_trouble = c_check.sources(path)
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

--- The modules whose code checks each file alone, with every module each requires short of `file_check_runners`: the
--- reading of Teal ([`internal.build.syntax_node`], [`internal.build.syntax_links`], [`internal.build.syntax_analyzer`]), the notes on the standard library
--- ([`internal.build.fix.near`]), the layout of YAML ([`internal.build.flow`]), of C and its rules ([`internal.build.c`]), and what
--- says the summary and tells cosmic's own tree ([`internal.build.tree`]), whose files a run over the whole of it covers. A
--- change to one can change what a run says of a file that did not change, so a run of `--changed` naming one covers the
--- whole tree ([`fix.narrowed`]). What checks the tree as a whole -- the build, the tree checks, the links -- is not among
--- them: such a run makes those checks over the whole tree anyway.
local file_checks: {string} = { "internal.build.syntax_node", "internal.build.syntax_links", "internal.build.syntax_analyzer", "internal.build.flow", "internal.build.c",
  "internal.build.fix.near", "internal.build.fix.laid", "internal.build.logger", "internal.build.tree",
  "internal.build.fix_voice", "cosmic.template" }

--- `file_checks` but the C rules ([`internal.build.c`]): what a module must be reached from, beside them, to check a file
--- other than a C file. A change to one only the C rules reach holds every C file to them and lays out no other
--- file that did not change ([`fix.narrowed`]).
local other_checks: mut {string} = {}
for _, module in ipairs(file_checks) do
  if module ~= "internal.build.c" then other_checks[#other_checks + 1] = module end
end

--- What the closure of `file_checks` stops at: a module that only runs a program for a check. [`cosmic.child`] runs
--- clang, zig and the bootstrap for [`internal.build.c`] and [`internal/build/zig.tl`], whose binaries bin/ and ci/cosmic-driver.pin pin;
--- through it the closure took the sandbox, the network and the tailnet, so a change to any of them laid out the
--- whole tree. Only the C rules read what it runs, and a run of `--changed` holds every C file to them only where one
--- changed; a change to it that moves what clang says is caught by internal/build/c's tests, by the next run holding the C
--- files, or by the weekly run over the whole tree. What a check also requires another way stays in the closure.
local file_check_runners: {string} = { "cosmic.child" }

--- What else a run of `--changed` covers the whole tree for, by a path's first directory, and why: what the program and
--- the clang that reads each C file are built from or run on. A test there (`core/*_test.tl`) is none of these.
local file_check_dirs: {string: string} = {
  ["vendor"] = "the program is built from vendor/",
  ["patch"] = "the program is built from patch/'s records",
  ["bin"] = "bin/ pins zig, whose clang reads each C file",
  ["core"] = "the program runs on core/, whose headers each C file reads",
  ["cmd"] = "the program starts in cmd/",
}

--- Of the paths `file_check_dirs` and `file_check_files` cover, what only a C file is checked against: core/'s
--- headers, which each C file reads and the program's own C compiles; the zig whose clang reads each C file, and the
--- script that fetches it; and the cosmic the C rules run clang through. Any other path of core/ or bin/ is part of
--- the program that lays out every file.
local function c_check_path(path: string): boolean
  if path == "bin/zig" or path == "bin/zig.pin" or path == "ci/cosmic-driver.pin" then
    return true
  end
  return path:match("^core/[^/]+%.h$") ~= nil
end

--- As `file_check_dirs`, by a file's whole path: this verb, what
--- builds and writes the program (the image [`identity.record_fingerprint`]
--- names, less the directories above), and the pin of the cosmic the C
--- rules run clang through ([`internal.build.c`] gives the compiler it to read).
local file_check_files: {string: string} = {
  ["internal/build/fix/init.tl"] = "this verb checks each file",
  ["build.zig"] = "the program is built by build.zig",
  ["build.zig.zon"] = "the program is built by build.zig",
  ["internal/build/vendor_libs.zig"] = "the program's vendored libraries are built by internal/build/vendor_libs.zig",
  ["internal/build/aws_lc.zig"] = "the program's vendored libraries are built by internal/build/vendor_libs.zig",
  ["internal/build/launcher.tl"] = "the program is written by internal/build/launcher.tl",
  ["internal/build/artifact.tl"] = "the program is written by internal/build/artifact.tl",
  ["internal/cosmic/artifact_layout.tl"] = "the program is written by internal/cosmic/artifact_layout.tl",
  ["internal/build/patch.tl"] = "the program's vendored libraries are patched by internal/build/patch.tl",
  ["ci/cosmic-driver.pin"] = "the C rules run clang through the cosmic it pins",
}

--- `path` as a path under `root` without a leading `./` or trailing
--- `/`, "" for the root itself; nil for one outside it.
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

--- Whether `file`, a path under the root, is `named` or under it.
local function inside(file: string, named: string): boolean
  return named == "" or file == named or String.starts_with(file, named .. "/")
end

--- The files, under the root, of the modules `checks` names and
--- every module they require, short of `file_check_runners`, as the running program's `databases`
--- ([`Store.databases()`]) hold them: nil, and why, where they hold
--- none of one.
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

--- The files a run of `--changed` lays out: of `every`, the whole
--- tree's ([`fix.chosen`] with no path named), those `changed` names
--- (a path of `root`, or a directory holding them), which name what
--- changed since a tree a run over the whole of it passed. Every C
--- file is held to its rules when one of them changed, since a rule
--- reads other files. The run is whole, and makes every check that
--- spans files over `every`: the tree checks, the asserts the build
--- refuses, the links, and a note on the standard library, which reads
--- the docs of all of it. A path named that was removed lays out
--- nothing.
---
--- Where a path named is part of what checks each file alone
--- (`file_checks`, read from `databases`, and the like), a file that
--- did not change can be judged otherwise, so it returns `every` itself,
--- `widened` saying why; as it does for a path outside `root`. Where
--- every such path is part of what checks C files alone ([`c_check_path`],
--- and what only [`internal.build.c`] requires), it lays out every C file and
--- only the other files named, `c_widened` saying why. `databases` is the
--- program's own ([`Store.databases()`]), which name its modules' requires.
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
  -- Why `path` is part of what checks each file alone, if it is, and whether only of what checks C files.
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
  -- A note on the standard library fails the run, and reads the docs
  -- the program carries of every file of it, which a change to what
  -- writes them can move as well as a change to one of them.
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

--- Lays out each YAML file of `files` ([`internal.build.flow`]), writing it back
--- unless `checking`: each one that changes, or would, is appended to
--- `changed`, and each one refused -- not in flow style, or not one
--- [`flow.format`] takes -- to `failures`, with why.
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

--- The new text of `file`, a file of `kind` whose spans were linked, as it is written: what the verb makes of it with its
--- links in, or nil and why when linking moved the layout of C. Linking changes the text of comments only, which the layout of
--- Teal never reads, so a Teal file laid out stays so ([`internal/build/fix/grammar_tool_test.tl`] holds it).
local function relaid(kind: string, linked: string): string?, string
  if kind == "c" then
    local out, trouble = c_check.laid_out(linked)
    if out == nil then return nil, trouble end
    if out ~= linked then return nil, "linking its spans changes its layout" end
  end
  return linked, ""
end

--- The files of the tree at `root` by name, as [`Context.named_files`] returns: each a link may name, so none under
--- the root's `o/` or a `.git`, nor what `left_alone` says the tree ignores, whose directories are not walked. Walked
--- once, when first asked: only a path that names no file asks.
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

--- Where a run of [`fix.links`] reads off each list at the start of a file's links, and the resolver's count then, so
--- that what the file adds is its verdict.
local record Said
  out: integer
  would: integer
  redefined: integer
  unchecked: integer
end

--- Takes the verdict kept under `key` where each answer it was given is the same now, adding its lines to the lists
--- and its count to the resolver's; returns whether it did. It takes none that asked symbols which have moved and cannot
--- be read now.
local function recall_links(memo: fix.LinkMemo, key: string, resolver: link_resolve.Resolver, out: mut {string},
                            would: mut {string}, redefined: mut {string}): boolean
  local text = memo.get(key)
  if text == nil then return false end
  local rows = check_memo.decode(text)
  -- Symbols read as they did when the verdict was kept answer each query as they did then, unread.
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
  -- Symbols that moved and answer each query as they did: the verdict is kept again under what they are now.
  if symbols_row ~= nil and symbols_now ~= nil and not symbols_same then
    local again: mut {{string}} = {}
    for index, row in ipairs(rows) do
      again[index] = if index == symbols_row then { "y", symbols_now } else row end
    end
    memo.put(key, check_memo.encode(again))
  end
  return true
end

--- Keeps what the file's links added to the lists since `said`, with each question its resolution asked and the answer
--- it was given, under `key`. Once the resolver met trouble reading the symbols, no file is kept, since what it says of
--- a symbol from then on can be that trouble.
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

--- The key the verdict of `file` is kept under: its name, the path it is, what kind of file it is and its text.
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

--- The least number of files [`fix.fan_links`] looks up to tell a memo that holds few of them from one that holds most.
--- A shorter list is looked up whole.
local sampled <const> = 32

--- Works out, in copies of this process ([`internal.build.memo_fan`]), the verdict of each of `files` that `kept`
--- does not hold, and keeps it, so that [`fix.links`] then resolves none of them. `opened` runs in a copy, which can use
--- no database this process opened: it gives what the copy resolves against and recalls reads by, as [`fix.links`]
--- takes them. Where a sample of the files finds most of them held, none is worked out here: to read and look up each file
--- twice costs a run with nothing to do more than copies save it. Returns how many verdicts the copies made.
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

--- What is wrong with the links of `files` ([`internal.build.links`]), each line
--- `file:line: link: ...`, the file as named; a file that cannot be
--- read is one line of its own. What each link names is looked up in
--- `context`, once for every file. A note says how many links were not
--- checked against symbols the context did not have.
---
--- A Teal file's links are read off the new syntax tree ([`internal.build.syntax_links`]) and it is written with its spans linked at
--- their own positions, never laid out.
---
--- `mode` "write" links each plain span [`internal.build.links`]'s `rewrite`
--- would, writes the file, and checks its links as written; "check"
--- lists each such span in `would` and writes nothing. With no mode,
--- no span is looked at. "write" writes no link and no definition once
--- `context` says its symbols are stale, since the tree does not build: a span
--- the last build reads one way may name two symbols, or another, as the tree
--- stands. A note counts what it left.
---
--- What a file's links read of its parse is `facts` of it, else what `recall` gives for its text as read now, else a
--- parse of it again.
function fix.links(context: link_resolve.Context, files: {string}, mode?: string,
                   facts?: {string: links.Facts}, kept?: fix.LinkMemo,
                   recall?: function(file: string, source: string): links.Facts?): fix.Linked
  local known: {string: links.Facts} = facts or {}
  -- A path the tree ignores is no link's target. Only this layer asks: `context` is the build's, and a copy is enough.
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
  -- The spans a "write" left plain, and the files whose definitions it left, the symbols being stale.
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
      -- What this file adds to each list, kept as its verdict.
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

--- Leaves why the build made to resolve a link failed in `unbuilt` of `target`.
local function leave_why(target: LinkSource, why: string)
  target.unbuilt = why
end

--- Where `fix` reads what links name, over the project at `root`: its
--- databases (`databases`, as [`docs.databases`] returns), opened when
--- a link first names a symbol. The project is built first
--- (`rebuild_here`), so an edit is seen; a run whose own checks built the
--- tree answers how that went there, and builds nothing. Outside cosmic's
--- own tree (`own`), a project with no projection once that build
--- has run (one that failed, or a `rebuild_here` that made none) has no
--- symbols of its own yet, which the context says rather than failing
--- links to them. `close` closes what was opened. A build that fails
--- leaves why in `unbuilt`. The files it refused, which `refused`
--- lists once it has run ([`rebuild.refused`]), are the modules the
--- context says did not build ([`Context.refused`]). A build that
--- refused only files apart from the tool built all the same
--- ([`rebuild.apart`]), and lists them too.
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
  -- The view once opened, or why it could not be: opened once, whether the symbols or their digest ask first.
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
  -- What the view's databases hold: the signature of each projection it opened, which a write of other docs moves
  -- ([`internal.build.writer`]'s `signature_sql`), and the binary's identity for its own database. Nil where one has no
  -- signature, or the store holds a database beside the binary's.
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
  -- `ci/` also runs on the pinned release from a copy of it alone, whose `check` refuses a link it cannot follow.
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
  -- What that build read of a module is the file and the hash its database keeps of it.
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

--- `near`'s notes on the exported functions of `files`, each line
--- prefixed with its file: a test, an example or a declaration file
--- offers nothing to compare, nor does a file outside `root`. The module
--- a file declares is read off its path under `root`, as the build names
--- it (`a/b.tl` and `a/b/init.tl` are both `a.b`). `databases` is where the
--- standard library's docs are read, in search order: fix's `run` hands it
--- [`Store.databases()`]. `ready` is each file's candidates
--- ([`FixRead.candidates_from`]), where a parse made already found them; a file
--- missing here is read and parsed again. Returns one line per note,
--- `file:line: message`.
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
  --- The `Old=new` of `--rename`, made before the rest of the run ([`rename_first`]).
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
  mut changed?: {string}
  --- The changed files whose only change was a link written.
  mut link_only?: {string:boolean}
  --- Of a run that writes nothing: whether `cosmic fix` would rewrite an error of the files named.
  mut mendable?: boolean
  --- The files checked alone that the checker refuses, as the run named them ([`check_alone`]).
  mut apart_refused?: {string: boolean}
  mut failures?: {string}
  --- The Teal files that are not laid out, which a check fails on ([`lay_out_teal`]).
  mut unlaid?: {string}
  --- For each of those files, what its layout changes, as a unified diff ([`fix.layout_diff`]).
  mut unlaid_diff?: {string:string}

  -- The C ([`lay_out_c`]).
  mut c_files?: {string}

  -- The Teal ([`lay_out_teal`]). `facts` holds what the links read only of a file whose read the read memo does not keep;
  -- the links read the others back from the memo, by `read_salt` ([`recall_reads`]).
  mut facts?: {string: links.Facts}
  mut read_salt?: string
  mut ready?: {string: {near.Candidate}}

  --- What main's checks passed, and whether it was looked for ([`landed_of`]).
  mut landed?: Landed
  mut landed_asked?: boolean

  -- The build's refusal ([`find_unbuilt`]).
  mut unbuilt?: string
  -- The files that build refused ([`rebuild.refused`]), as it left them.
  mut unbuilt_files?: {string}
  -- Whether that build left the projection as the tree stands (it built, or its run stamp held), not refused, unchecked
  -- or of another schema: what reads it after need not build it again.
  mut fresh?: boolean

  -- The tree checks ([`run_tree_checks`]).
  mut findings?: {string}
  --- Why their build of the whole tree failed, where it did.
  mut tree_unbuilt?: tree_checks.Unbuilt
  -- Whether a narrowed run's build failed: `unbuilt` is set too where it passed and left out a file apart that the run
  -- names, whose projection is the tree's as it stands.
  mut build_failed?: boolean
  --- The check of `ci/` on the pinned release, running beside the tree's ([`internal.build.fix.pinned_ci`]).
  mut ci?: PinnedCi.Started

  -- The links ([`check_links`]).
  mut linked_out?: fix.Linked
  mut links_unbuilt?: string
end

--- Makes the `--rename` the command line asks for ([`internal.build.fix.rename`]), before the run lays out and builds
--- the tree. Returns the exit code when the rename is refused, else nil.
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
    voice.complain("--rename left " .. String.counted(#done.left, "line") .. " named above: edit them by hand")
    return 1
  end
  ctx.renamed = done.written
  ctx.renamed_module = done.module
  return nil
end

--- Hands the rest of a `--rename` line over to a tool built from the renamed tree, as the next line after an edit by hand
--- does, with `paths` for it to check: this tool's own documentation and code hold the old name. It returns the exit code to
--- stop with, or nil to go on: the tool is no part of what was renamed, as in a project.
local function go_on_rebuilt(ctx: Fix, paths: {string}): integer?
  if not assert(ctx.standing).own or #(ctx.renamed or {}) == 0 then return nil end
  -- This run may have been entered by a rebuild itself, and the tree has moved since.
  reboot.release_entry()
  -- From the root, which is the working directory: the line is also told to a person.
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

--- Starts the check of `ci/` on the pinned release beside a run over the whole tree.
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
  -- The root named (`cosmic check .`) is the whole tree, its files named as a run that names nothing names them: what is
  -- kept of a file by its name is one row for both.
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
  -- A named path the verb would not take counts among the files the run
  -- covers, so the summary says how many of everything asked for was
  -- refused rather than only how many of what survived the naming.
  ctx.counted = #files + #picked.c_files + #picked.flow_files + #picked.checked +
    #picked.templates + #picked.refused
  local failures: mut {string} = {}
  ctx.changed = {}
  ctx.failures = failures
  for _, why in ipairs(picked.refused) do
    failures[#failures + 1] = why
  end
end

--- Parses each template, which has no layout to write back: one the
--- template compiler refuses fails the run with its own reason
--- (`file:line:col: ...`).
local function check_templates(ctx: Fix)
  local picked = assert(ctx.picked)
  local failures = assert(ctx.failures)
  for _, file in ipairs(picked.templates) do
    local source, read_trouble = Fs.read(file)
    if source == nil then
      local said = tostring(read_trouble)
      failures[#failures + 1] = said -- checked: view_written
    else
      local made, why = template.compile(source, file)
      if made == nil then
        local said = tostring(why)
        failures[#failures + 1] = said -- checked: view_written
      end
    end
  end
end

--- What main's checks passed of the run's tree ([`Landed.at`]), found once.
local function landed_of(ctx: Fix): Landed?
  if ctx.landed_asked ~= true then
    ctx.landed_asked = true
    ctx.landed = Landed.at(assert(ctx.root))
  end
  return ctx.landed
end

--- Lays out and checks the C files, then lays out the YAML.
local function lay_out_c(ctx: Fix)
  local picked = assert(ctx.picked)
  local root = assert(ctx.root)
  local changed: mut {string} = assert(ctx.changed) -- checked: view_as_mut
  local failures: mut {string} = assert(ctx.failures) -- checked: view_as_mut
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
  -- What the C layout found laid out is kept as the Teal formatter's is ([`internal.build.fix.laid`]), so a file whose text
  -- and layout have not changed is not laid out again.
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
      out, layout_trouble = laid.lay_out_c(kept, source, c_check.laid_out)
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
  -- What the checks made of the compile of each file is kept in the build directory, so that a file whose inputs have not
  -- changed is not compiled again; without the memo every file is.
  local memo: Sqlite.Handle? = nil
  if #compiled > 0 then
    local opened, _ = Sqlite.open(build_paths.resolve(root).translate_check, { writable = true })
    memo = opened
  end
  -- The core's own C is also run through clang's static analyzer.
  local analyze: mut {string: boolean} = {}
  for _, file in ipairs(compiled) do
    if c_check.analyzed(under(root, file) or file) then analyze[file] = true end
  end
  -- Every variant's dump is made under the core's warnings, so a warning only macOS's or aarch64's branch of a file makes
  -- fails here and not first in that leg's CI.
  local outcomes = c_check.check(root, compiled, nil, nil, memo, analyze, true, function(): Landed?
    return if ctx.standing ~= nil and assert(ctx.standing).own then landed_of(ctx) else nil end
  end)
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
        -- Named only when the variants it was found in are not all that
        -- its file was checked under.
        local seen = if variants ~= nil and #variants < #assert(outcome.variants) then
          " [" .. table.concat(variants, ", ") .. "]" else "" end
        table.insert(failures, f.file .. ":" .. tostring(f.line) .. ": " .. f.rule ..
            " in " .. f.within .. seen .. ": " .. f.message)
      end
    end
  end
  fix.lay_out(picked.flow_files, ctx.checking == true, changed, failures)
end

--- How many lines of a layout's diff [`fix.layout_diff`] shows.
local LAYOUT_DIFF_LINES <const> = 40

--- The unified diff from `source` to the layout `would` that `file` would have, cut after [`LAYOUT_DIFF_LINES`] lines
--- with a line that says how many more there are.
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

fix.MENDS = "`cosmic fix <paths>` mends at least one error for you"

--- What a check says of the layout of `file`, which is not laid out and has errors too, in place of [`fix.layout_diff`].
function fix.unlaid_and_refused(file: string): string
  return "not laid out  " .. file .. "; `cosmic fix` lays it out"
end

--- Whether `file`, a Teal file a run of `cosmic fix` over `root` covers, is checked and never laid out: the core's Teal
--- in cosmic's own tree (`own`). A run over the whole tree passes it over (`not_source`), so a run that names one leaves
--- its layout as it is too, rather than rewrite lines the whole tree's check accepts.
function fix.left_unlaid(root: string, file: string, own: boolean): boolean
  if not own then return false end
  local real_root, _ = Fs.absolute(root)
  local real, _ = Fs.absolute(file)
  return real_root ~= nil and real ~= nil and real:sub(1, #real_root + 6) == real_root .. "/core/"
end

--- Lays out the Teal file `file`, whose text is `source` and whose parse is `chunk`, with [`internal.build.fix.format`] (`layout`
--- makes the layout it checks, as `format`'s does): a layout that passes is written unless `checking`, and a file
--- the formatter refuses, or whose layout the parser refuses, is never written. `kept` is the memo of what was found
--- laid out ([`internal.build.fix.laid`]). `held` is what the file holds where `source` is not it, but the text with its
--- syntax errors fixed.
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
  -- What the later phases read is the file as it will stand, so a layout they cannot read is refused unwritten.
  local again, again_refusal = SyntaxNode.parse(text, file)
  if again == nil then
    return { state = "refused", text = source, chunk = chunk, why = file .. ": its layout does not parse: " .. again_refusal }
  end
  local why = Put.over(file, held or source, text)
  if why ~= "" then return { state = "unwritten", text = source, chunk = chunk, why = why } end
  return { state = "written", text = text, chunk = again, why = "" }
end

--- `list` as a list of its own, which a phase may add to and hand back: the lists of `ctx` are views.
local function copied(list: {string}): mut {string}
  local out: mut {string} = {}
  for _, item in ipairs(list) do
    out[#out + 1] = item
  end
  return out
end

--- The kind of the check memo that keeps what was read off each Teal file ([`internal.build.fix.read_memo`]).
local READS <const> = "read"

--- The text `source` of the Teal file `file`, which does not parse, with the fix of each syntax error written in, and a line
--- that tells each, in the words of [`internal.build.fix.rewrites`]; nil where an error has no fix to write
--- ([`SourceParse.repaired`]).
local function mended_syntax(file: string, source: string): string?, {string}
  local dialect: Ast.Dialect = if String.ends_with(file, ".d.tl") then "decl" else "tl" end
  local given = SourceParse.source(Declarations.module_of(file), file, source, dialect)
  local parsed = SourceParse.parse(given)
  local told: mut {string} = {}
  for _, e in ipairs(parsed.syntax) do
    local repair = e.repair
    if repair ~= nil then
      local was = String.trim(source:sub(repair.offset, repair.offset + repair.length - 1))
      local becomes = String.trim(repair.text)
      told[#told + 1] = file .. ":" .. tostring(e.y) .. ":" .. tostring(e.x) .. ": " .. e.code .. ": " ..
        (if was == "" then "`" .. becomes .. "` written" elseif becomes == "" then "`" .. was .. "` deleted" else
          "`" .. was .. "` -> `" .. becomes .. "`" end)
    end
  end
  return SourceParse.repaired(given, parsed, true), told
end

--- Whether `source`, the Teal file `file`, does not parse and `cosmic fix` writes the fixes that make it parse.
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
  -- What the links read of each Teal file, from the parse it was read by.
  local facts: mut {string: links.Facts} = {}
  -- What the notes compare of each file.
  local ready: mut {string: {near.Candidate}} = {}
  -- What the formatter found laid out is kept in the build directory, so that a file whose text and formatter have not
  -- changed is not formatted again; without the memo every file is.
  local memo: Sqlite.Handle? = nil
  local kept: laid.Kept? = nil
  if #files > 0 then
    local opened, _ = Sqlite.open(build_paths.resolve(given.root).translate_check, { writable = true })
    memo = opened
    if memo ~= nil then kept = laid.begin(memo) end
  end
  -- Each file's text, read once: formatted first in copies of the process where many are not known laid out.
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
  -- What was read off each file is kept too, by its path and text, so a file laid out as it stands is not parsed again.
  -- Only a run over the whole tree keeps what the tree checks read of each file, so only its reads are kept.
  local reads_kept = false
  local read_salt = ""
  if memo ~= nil and kept ~= nil then
    local prepared, _ = check_memo.prepare(memo, READS, true)
    reads_kept = prepared
    read_salt = ReadMemo.salt(given.root)
  end
  -- A run over the whole tree reads, in copies, the files laid out as they stand that the memo holds no read of.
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
      -- What its links read stays in the memo until the links ask ([`recall_reads`]): only the rest is decoded.
      if text ~= nil then held = ReadMemo.decode(text, true) end
    end
    if source ~= nil and held ~= nil and laid.format(kept, source, file).text == source then
      FixRead.take(file, source, held, nil, ready)
    elseif source == nil then
      failures[#failures + 1] = read_trouble or (file .. ": not read")
    else
      parsed = parsed + 1
      local whole = SyntaxNode.parsed(source, file)
      -- A file whose every syntax error has a fix that is a respelling ([`Parser.Repair`]) is read, and written, with them. A
      -- run over the whole of cosmic's own tree leaves them to a run that names the files, as [`make_rewrites`] does.
      local mended: string? = nil
      local mends: {string} = {}
      if #whole.errors > 0 and not picked.whole and not core_teal(file) then
        mended, mends = mended_syntax(file, source)
        if checking and mended ~= nil then
          -- Told, and the file left as it is.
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
  -- A run of `--changed` lays out only the files named, but its tree checks read every file's requires and early
  -- returns: the files not named tell them what the memo kept of their read, or each test file is parsed again.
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

--- Lays out each Teal file ([`internal.build.fix.format`]), keeping what the parse of its text gives the later phases. A plain run
--- writes the layout of a file that is not laid out and lists it as changed. `cosmic check` writes nothing and fails on the
--- files that are not laid out, naming them ([`internal.build.fix.laid`] holds what a file laid out costs a later run). A file the
--- formatter refuses is never written, and is told with the reason: a failure of a plain run and of a check.
--- A file the new parser does not read fails in the new parser's words, with its fix.
--- What it read joins the run's failures and changes ([`fix.read_teal`]).
local function lay_out_teal(ctx: Fix)
  local read = fix.read_teal({
    root = assert(ctx.root), files = assert(ctx.files), picked = assert(ctx.picked), checking = ctx.checking == true,
    own = ctx.standing ~= nil and assert(ctx.standing).own, failed = #assert(ctx.failures) > 0,
    landed = function(): Landed?
      return landed_of(ctx)
    end,
  })
  for _, line in ipairs(read.rewrote) do
    voice.say((if ctx.checking == true then "would rewrite " else "rewrote " end) .. line)
  end
  if ctx.checking == true and #read.rewrote > 0 then ctx.mendable = true end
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

--- `made`, the check of `source`, the file `file` checked alone, with the rewrites of its errors made: told and written, laid
--- out, and the check of what is left answered. `cosmic check` only tells them, and answers `made`; so does a run that
--- cannot write the file, and why.
local function rewrite_alone(ctx: Fix, file: string, source: string, made: Pipeline.Alone,
                             options: Pipeline.Options): Pipeline.Alone, string
  if #(made.edits or {}) == 0 then return made, "" end
  local fixed = Rewrite.fixed(source, function(now: string): Pipeline.Alone
    return Pipeline.checked_alone(file, now, options, nil, nil, true)
  end, function(result: Pipeline.Alone): {Rewrite.Edit}
    return result.edits or {}
  end, FixRewrites.ROUNDS)
  local checking = ctx.checking == true
  if checking then
    ctx.mendable = true
  else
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
  for _, line in ipairs(Rewrite.told(file, fixed.made)) do
    voice.say((if checking then "would rewrite " else "rewrote " end) .. line)
  end
  return if checking then made else fixed.checked end, ""
end

--- The named files that are no input of the project ([`fix.Chosen`]'s `alone`), which the build never reads and so
--- [`find_unbuilt`] cannot vouch for: each is checked on its own as `cosmic check --standalone` checks a file ([`Pipeline.lone`]),
--- and the checker's refusal fails the run like a finding of the tree. The log says each was checked alone. The checker's
--- rewrites are written into it as [`make_rewrites`] writes them into a file of the tree.
local function check_alone(ctx: Fix)
  local named = assert(ctx.picked).alone
  if named == nil or #named == 0 then return end
  local root = assert(ctx.root)
  local failures: mut {string} = {}
  for _, line in ipairs(assert(ctx.failures)) do
    failures[#failures + 1] = line
  end
  local apart: mut {string: boolean} = {}
  local options, options_trouble = Pipeline.alone()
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
      local made: Pipeline.Alone? = nil
      if options ~= nil then
        made = Pipeline.checked_alone(file, source, options, nil, nil, true)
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
      local made, unwritten = rewrite_alone(ctx, file, source, Pipeline.checked_alone(file, source, options, nil, nil, true), options)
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

--- A tree the build refuses fails the run, saying why: a PASS would read as a tree that builds, which `cosmic test` then
--- refuses. The new checker's build, in its own words: over the whole tree the tree checks' projection says so; a
--- narrower run builds the project here.
local function find_unbuilt(ctx: Fix)
  local picked = assert(ctx.picked)
  local unbuilt: string? = nil
  local fresh = false
  if not picked.whole then
    local built, why = rebuild.here(voice.verb, true)
    if not built then unbuilt = why end
    ctx.build_failed = not built
    fresh = built and rebuild.held() == ""
    -- A build that refused only files apart from the tool (a scratch script at the root, another app) wrote the
    -- projection without them: the run fails for them only where it names one, and says why they were left out.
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

--- Where the build refused a run over some paths, writes the checker's rewrites of its errors into the Teal files named
--- ([`internal.build.fix.rewrites`]), laid out, and builds again: a file whose errors were all mechanical builds now. Each
--- rewrite is told; `cosmic check` writes none, and tells what it would make. A run over the whole tree leaves them to a run
--- that names the files: there the tree checks build it, not this.
local function make_rewrites(ctx: Fix)
  local picked = assert(ctx.picked)
  if ctx.unbuilt == nil or picked.whole then return end
  local root = assert(ctx.root)
  -- Only a file the build refused for what it holds has errors to rewrite; a run that names none builds nothing more.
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
  for _, line in ipairs(made.told) do
    voice.say((if checking then "would rewrite " else "rewrote " end) .. line)
  end
  if checking and #made.told > 0 then ctx.mendable = true end
  for _, line in ipairs(made.notes) do
    voice.say(line)
  end
  local failures = copied(assert(ctx.failures))
  local told: mut {string: boolean} = {}
  for _, line in ipairs(failures) do
    told[line] = true
  end
  for _, line in ipairs(made.failures) do
    -- A link that is not laid out was told when its layout was not written.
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

--- Where the build refused a run over some paths of cosmic's own tree, tells each finding it refused on a line that lost a
--- marker HEAD holds ([`CeilingsBase.lost_markers`]), with the marker to put back.
local function tell_lost_markers(ctx: Fix)
  local unbuilt = ctx.unbuilt
  if unbuilt == nil or assert(ctx.picked).whole or not assert(ctx.standing).own then return end
  local refusal: mut {string} = {}
  for line in (unbuilt .. "\n"):gmatch("([^\n]*)\n") do
    refusal[#refusal + 1] = line
  end
  for _, line in ipairs(CeilingsBase.lost_markers(assert(ctx.root), refusal)) do
    voice.say(line)
  end
end

--- The text of `file`, the tree at `root`'s, written with `edit` made to it; the file is listed in `changed` where its
--- text changed. A file that cannot be read or written is a failure.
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

--- The spots of `spots` by file, with the files in order.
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

--- Removes the stale markers the tree checks of the tree at `root` found in `sink`, listing each file it wrote in `edited`.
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

--- A run of some paths in cosmic's own tree holds the markers of the Teal files it names to the merge base with main, as a
--- run over the whole tree holds every file's ([`internal.build.ceilings_base`]): a marker only falls. The check reads only the text
--- of those files and of the same files at the base, so it costs a narrowed run little, and a marker that rose fails here
--- and not minutes later in CI's check of the tree. The other tree checks still need the whole tree.
local function hold_named_markers(root: string, files: {string}, findings: mut {string})
  local env = Env.all()
  -- CI holds the markers in its check of the tree, which names the base; a narrowed run there has none to name.
  if env["GITHUB_ACTIONS"] == "true" and (env["COSMIC_CEILINGS_BASE"] or "") == "" then return end
  local counts: mut {string: {string: integer}} = {}
  for _, file in ipairs(files) do
    -- The base's files are named from the root, as the whole tree's are.
    local named = under(root, file)
    local path = if named ~= nil then (named:gsub("/+", "/")) else nil end
    local source, _ = Fs.read(file)
    if path ~= nil and path ~= "" and source ~= nil and Markers.mentions(source) then
      local held = Markers.counts(source, path)
      if next(held) ~= nil then counts[path] = held end
    end
  end
  if next(counts) == nil then return end
  local held = CeilingsBase.check(root, env, CeilingsBase.live(root), counts)
  for _, line in ipairs(held.lines) do
    findings[#findings + 1] = "ceilings: " .. line
  end
  if held.note ~= "" then voice.say("ceilings: " .. held.note) end
end

--- Each of `files` by its path under `root`, the real path with no `..` left, which is the name the whole tree's checks
--- and their exemptions use; a file outside `root` is left out.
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

--- In a project that is not cosmic's own tree, the errors of the declaration files the run names
--- ([`tree_checks.project_declarations`]), after its build: one failure for each file.
local function hold_project_declarations(ctx: Fix, root: string)
  local named: mut {string: boolean} = {}
  local files = assert(ctx.picked).files
  local real = named_files_of(root, files)
  for _, file in ipairs(files) do
    -- A link to a file outside the project is an input by the name it has in it.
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

--- Over the whole of cosmic's own tree, what only the whole tree can settle ([`tree_checks.whole`]), and the stale
--- markers it found removed where the run mends; over some paths of it, the checks that cost a few seconds
--- ([`tree_checks.named`]), and the stale markers of those files removed alike. A finding is the tree's, not a file's, so it
--- is counted apart. In any other project, the errors of its declaration files.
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
    -- Counted once the stale ones are gone.
    hold_named_markers(root, picked.files, findings)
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

--- The memo [`fix.links`] keeps each file's verdict in, in the build directory of the tree at `root`, begun, and the
--- salt of its keys: the import closure of the code that resolves links ([`check_memo.closure_salt`]) in the tree's
--- projection, this module's own text, the declarations of the program's globals (lang/prelude.d.tl and
--- lang/stdlib.d.tl) and the running core ([`tree_checks.core_digest`]), whose globals a link to a standard value
--- resolves against ([`internal.build.link_resolve`]'s `standard`): off CI the core is named by those declarations alone, so a
--- global the core adds or drops behind the same declarations is seen by CI. Nil where any cannot be had; every file's links are then
--- resolved.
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

--- What the links read of a Teal file, from the read memo ([`lay_out_teal`]) by `salt`, for the text the links read:
--- the parse of each file of a tree, held from the layout to the links, is some 100 MB, and the checks of the tree
--- fork copies of the process between the two, each of which would carry it. Nil where the memo is not kept or does not
--- open, and for a file it does not hold; the second result closes the memo where this opened it. The read memo is a table of the file
--- [`link_memo`] opens: `open`, when given, is that handle, since a second one would wait on its writes for good.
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

--- Every link, once the files are as the run leaves them. What a link
--- names is read from the project's databases, rebuilt first so a
--- narrowed run sees the tree as it stands; over the whole tree, the
--- tree checks just wrote them.
--- `root`, [`rebuild.here`] and [`docs.databases`] are the working
--- directory, which a run started below the tree's root has already
--- moved to that root ([`cmd/cosmic/tree_root.tl`]).
local function check_links(ctx: Fix)
  local c_files = assert(ctx.c_files)
  local ready = assert(ctx.ready)
  local root = assert(ctx.root)
  local picked = assert(ctx.picked)
  local every = assert(ctx.every)
  local files = assert(ctx.files)
  local changed = assert(ctx.changed)
  -- The files already listed as changed: a link written is listed only for a file that was not.
  local listed: mut {string: boolean} = {}
  for _, file in ipairs(changed) do
    listed[file] = true
  end
  local own = assert(ctx.standing).own
  local linked: mut {string} = {}
  local groups: {{string}} = { files, c_files, picked.checked }
  -- A run of `--changed` checks every file's links, but takes the verdict of each whose text and answers are the same
  -- from the memo ([`link_memo`]), as a run over the whole tree does.
  if picked.every ~= nil then groups = { every.files, every.c_files, every.checked } end
  for _, group in ipairs(groups) do
    for _, file in ipairs(group) do
      linked[#linked + 1] = file
    end
  end
  local linked_out: fix.Linked
  local links_unbuilt: string? = nil
  do
    -- Built even where no build has been made yet, so that a link resolves alike whether or not a `cosmic test` ran first.
    -- A whole run's tree checks have built it already, or say why it does not build.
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
    -- Known already where the run's own build failed: the links then hold back every write, whichever file is read first.
    local why = if tree_unbuilt ~= nil then tree_unbuilt.why elseif ctx.build_failed == true then ctx.unbuilt else nil end
    if why ~= nil then leave_why(source, why) end
    local memo: Sqlite.Handle? = nil
    local kept: fix.LinkMemo? = nil
    -- Only cosmic's own tree holds the code that resolves, which the salt is made of, and only a projection built from
    -- the tree as it stands says it: a whole run's tree checks have just written it, unless the tree did not
    -- build, and a narrowed run built it ([`find_unbuilt`]), unless that build failed. A narrowed run keeps the verdicts it did not ask for.
    local whole = picked.whole == true and picked.every == nil
    -- A run of `--changed` is whole: its tree checks wrote the projection, and its links are every file's.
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
    -- A refusal the build above met, or the tree checks', already fails the run.
    if unbuilt ~= nil and ctx.unbuilt == nil and tree_unbuilt == nil then
      links_unbuilt = "links: not rebuilt, resolved from the last build: " .. unbuilt
    end
  end
  -- Held no longer than the links need them.
  local link_only: mut {string:boolean} = {}
  ctx.facts = {}
  ctx.link_only = link_only
  for _, file in ipairs(linked_out.rewritten) do
    -- What the notes kept of its parse is of the text before.
    ready[file] = nil -- checked: view_written
    if listed[file] ~= true then
      -- Linking was the file's only change.
      link_only[file] = true
      listed[file] = true
      changed[#changed + 1] = file -- checked: view_written
    end
  end
  ctx.linked_out = linked_out
  ctx.links_unbuilt = links_unbuilt
end

--- Says the notes the links and the heuristics found. A note is a
--- heuristic's, and names what to look at; only one on the standard
--- library, in a run of cosmic's own tree, is a failure: the library as
--- it stands earns no note against itself, and a run over some paths
--- fails on it as the whole tree's check does. The notes compare with every
--- database the binary sees ([`Store.databases()`]).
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
      findings[#findings + 1] = "near: " .. line -- checked: view_written
    else
      voice.say("note  " .. line)
    end
  end
  if picked.whole then
    voice.say("tree checks: ran over the whole tree, " .. tostring(#findings) .. " found")
  end
end

--- What kinds the files of a run are, as "3 Teal + 2 Markdown files": a Markdown
--- file and a Teal one are checked alike but differently fixed. Files
--- refused before their kind was known are in the count and not here.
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

--- The count of files a summary says: "1 Teal file", "3 Teal + 2 Markdown
--- files", or the bare count where refused paths leave no kind to name.
local function files_said(ctx: Fix): string
  local picked = assert(ctx.picked)
  local kinds = kind_list(picked)
  if kinds == "" or #picked.refused > 0 then
    return plural.count(assert(ctx.counted), "file")
  end
  return kinds .. (if ctx.counted == 1 then " file" else " files" end)
end

--- What the summary of a run the build refused names as its cause: the files the build refused, the first few by name,
--- else the first line of why it failed.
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
  -- A file's own failure names it as it was given (`./a.tl`, or by its whole path), the build's as the tree's: compared by
  -- the tree's.
  local root = assert(ctx.root)
  local function plain(line: string): string
    local bare = line:gsub("^%./([^:]*): %./", "%1: ")
    local file = bare:match("^[^:]+")
    local named = if file ~= nil then under(root, file) else nil end
    return if file ~= nil and named ~= nil and named ~= "" then named .. bare:sub(#file + 1) else bare end
  end
  -- What to say, the lines of one kind in a section: too many of one kind leave the others their room.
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
  -- The files the build refused, by the places its refusal names, and those refused alone.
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
      -- Its errors are what to fix first: the diff would stand beside them, of lines that will change.
      fail(fix.unlaid_and_refused(file))
    else
      fail("not laid out  " .. file)
      local diff = unlaid_diff[file]
      if diff ~= nil then add(diff) end
    end
  end
  ended()
  -- How many files the refusals hold out is said however many of the refusals are not.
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
    -- The new checker's refusal lists every file it refused, one per line, among them a file the new parser could not
    -- read, whose line the file's own check said already.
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
  -- A file laid out that the build refused is not fixed: its layout is sound whatever its types (internal.build.fix.equiv), so
  -- it is written, but saying "fixed" beside its refusal reads as the refusal gone.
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
    if ctx.mendable == true then said[#said + 1] = fix.MENDS end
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

--- The key of a run of `check` over the whole of cosmic's own tree ([`internal.build.fix.verdict`]), read where the run
--- starts and again where it passes; nil for any other run, or where the key cannot be read.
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
  local git = ignored.answer(root) .. "\n" .. CeilingsBase.inputs(root, environment, CeilingsBase.live(root))
  local key, _ = Verdict.key({ root = root, argv = ctx.argv, environment = environment, tool = tool, git = git })
  return key
end

--- Where the keys of the runs that passed are kept: the build directory of the tree at `root`.
local function verdicts_path(root: string): string
  return build_paths.resolve(root).directory .. "/fix-verdicts"
end

--- What says on stderr which stage of a run over the whole tree begins, and how long the last took where that was 3 s
--- or more, so that a cold run, whose first stages take minutes, is not silent (the tree checks say their own,
--- [`internal.build.tree_checks`]). Given nil, it ends the stage that runs and begins none. A run of named paths says nothing;
--- one of `--changed` speaks, since it can read and lay out every file and resolves every file's links.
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

--- `cosmic fix [path...]`, or `cosmic check [path...]` where `checking`. Each phase above does one part, in
--- order, and the first to return an exit code ends the run. `asked` is what the command line asks.
--- `checking` is whether the run writes nothing, and fails on what a fix would write. Returns the exit
--- code: 0 when nothing is left to fix.
local function fix_verb(asked: fix.Asked, checking: boolean): integer
  voice.verb = if checking then "check" else "fix" end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    log:complain(tostring(root_trouble))
    return 5
  end
  local ctx: Fix = { argv = asked.argv, checking = checking, started = Clock.monotonic_ns(), paths = asked.paths,
    changes_only = asked.changed, rename = asked.rename, root = root }
  -- In cosmic's own tree the rules are the tree's: a tool
  -- older than the tree would check with the old ones and say nothing, so
  -- it rebuilds itself first and re-enters this command line.
  local code = reboot.stale_exit(asked.argv)
  if code ~= nil then return code end
  -- A run over the whole tree that reads what one that passed read finds what it found ([`internal.build.fix.verdict`]).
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
    -- With no paths named, the rest of the run lays out and checks the files the rename wrote, not the whole tree:
    -- in cosmic's own tree that is seconds, not minutes of the checks that span it.
    -- Those are the files it wrote and each Teal file that binds the module by `require`, where a use `cosmic uses`
    -- missed would hide: the build of them names any place left.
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
      -- A run the rename did not narrow covers what it would have without one.
      start_projects(ctx)
    end
  end
  -- Only a run over the whole of cosmic's tree makes the memoed checks worth sharing; one that cannot share makes
  -- them itself.
  if assert(ctx.picked).whole and assert(ctx.standing).own then
    local _, _ = tree_checks.share_checks()
  end
  -- A narrowed run holds no write lock of the memo while it checks, so it never waits behind a whole run beside it, nor
  -- makes one wait: its rows are written at the end of each kind, or dropped where the memo is busy.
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
  tell_lost_markers(ctx)
  run_tree_checks(ctx)
  phase:next("fix: links")
  stage("resolving the links")
  check_links(ctx)
  stage(nil)
  phase:next("fix: report")
  say_notes(ctx)
  code = report(ctx)
  -- Kept only where nothing changed while the run read it.
  if code == 0 and key ~= nil and whole_key(ctx) == key then
    local _, _ = Verdict.keep(verdicts_path(assert(ctx.root)), key)
  end
  return code
end

--- [`fix_verb`] under Lua's generational collector, and the incremental
--- one, Lua's default, after it. A run holds what the links read of every file
--- ([`links.Facts`]) from its parse to the end, and rebuilds its tree
--- meanwhile: the incremental collector traverses all of it again at
--- each cycle, which costs a whole run more than the rest of the links.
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

--- [`internal.build.fix.format`]'s `format` of `source`, the contents of the file `name`.
function fix.format_text(source: string, name: string): Format.Result
  return Format.format(source, name)
end

function fix.format_file(file: string, source: string)
  if identity.is_static(file) then return end
  local text = Format.format(source, file).text
  if text ~= nil and text ~= source then local _ = Put.over(file, source, text) end
end

return fix
