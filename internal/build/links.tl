--- Checks that each link in comments and Markdown resolves. `cosmic fix` applies these rules to Teal, C, Zig and
--- Markdown files in any project. A link is what CommonMark shows as a link. Anything else is prose and never fails.
---
--- A link takes one of three forms, as in Markdown and rustdoc:
---
--- - `` [`x`] ``, a shortcut whose target is `x`.
--- - `[text][label]`, `[text][]`, or `[label]` alone. A `[label]: target` line gives its target, either in the same
---   comment block (a run of comments on consecutive lines) or, in Markdown, anywhere in the file. A label may be a
---   code span. If it is, `` [`x`] `` is this form, not a shortcut.
--- - `[text](target)`, an inline link whose target is a URL or a path. The target contains no spaces (except inside
---   `<>`), none of `+*^$[]{}|\()`, and `%` only in a `%XX` escape, followed by at most a quoted title.
---
--- The following are prose and are never checked:
---
--- - a name in backticks alone (`` `x` ``)
--- - a reference whose label is undefined (`[i][j]`, `[%a_][%w_]*`), because CommonMark shows it as written
--- - brackets in any other shape (`[options]`)
--- - a footnote (`[^1]`)
--- - a code span (which ends with its paragraph), a fenced block, and a Teal long comment (`--[[ ]]`, code set aside)
---
--- A `[` right after a word, a `]`, a `)` or a `%` opens an index or a pattern, never a link. A line shaped as a
--- definition is prose if words other than a quoted title follow its target (`[0]: the first slot`), as CommonMark
--- reads it. It is also prose if its target is a number (`[1,0,0]: -25.0`), which names no place. Any other such line
--- is a definition. If a definition does not resolve and no link in its block uses it, the check reports what the
--- line was read as and how to write the brackets as text. A URL (`http://`, `https://`, `mailto:`) is not checked.
---
--- A shortcut's target resolves, in order, to:
---
--- 1. a name declared by the file itself: a local, function, parameter, record field or member (`Rec.field`), or enum
---    value; `alias.member` when `local alias = require("m")`, which refers to `m`'s member `member`; or a value in
---    the Lua standard library carried by cosmic (`string.format`, `print`; not `io`, `os` or `debug`, which cosmic
---    leaves out);
--- 2. for a name with `.` or `:` ([`Fs.read`], [`cosmic.fs`]), a symbol known to the project's databases, using the
---    rule `cosmic docs <word>` applies to an exact query ([`Doc.exact`], including a type's member through an
---    alias), or a module's member written in full ([`cosmic.fs.read`]). A bare name never resolves to another
---    module's symbol; it links only to a declaration in its own file, the standard library, or a file. Write another
---    module's symbol in full so a link does not change meaning when another module documents the same name. A full
---    name or a symbol from the linking file takes precedence over a symbol exported by another module under those
---    last names. A private symbol (a `local` declaration not exported by its module) can be linked from another file
---    only in full, and only if no exported symbol has that name;
--- 3. a file or directory in the tree, checked relative to the linking file's directory and then to the project root
---    (a leading `/` checks only the root). The resolved path must stay inside the root after following links and
---    must not be under the root's `o/` (a stale build directory). An `#anchor` must match a Markdown heading (`#` or
---    underlined), an `<a id>`, or an `<a name>`, following GitHub's anchor rules; `#anchor` alone refers to the
---    linking file. A `?query` suffix is stripped and `%XX` escapes are decoded.
---
--- A name the file declares wins outright, so a local shadows a symbol of the same name. Otherwise, a shortcut must
--- match exactly one symbol or file. A shortcut that matches two symbols, or a symbol and a file, fails and lists
--- each match spelled in full (a file as `./path`), so the link can name the target it means. The target of an inline
--- link or a definition is treated as a path first, as in Markdown: a file it names wins, and only a target that
--- names no file is resolved as a name. If a full name matches nothing and exactly one symbol is declared under its
--- last name (such as a function that moved to another module), that symbol is suggested. If the tree's own files
--- declare any matches, only those are counted. Likewise, a path that matches nothing is offered the single file of
--- its name. The link is never rewritten to the suggestion.
---
--- When the project has no database of its own yet ([`Context.unbuilt`]), a shortcut that resolves to nothing is
--- counted instead of failing. Its symbol may be one the build would record.
---
--- `cosmic fix` also turns plain code spans into links (`rewrite`). By the rule in [`link_resolve.linkable`],
--- `` `x` `` becomes `` [`x`] `` when `x` is a full name matching one symbol, a file in the tree, or a top-level
--- declaration in its own file. `cosmic check` fails on each link `cosmic fix` would make. A Markdown file also gets
--- the definitions GitHub needs to show those links, in a block at its end. A definition whose label is a code span
--- must name the file the label names, or the file that declares its symbol.
---
--- [`internal.cosmic.link_text`] handles parsing, [`internal.build.link_files`] extracts text from C, Zig and
--- Markdown files, and [`internal.build.link_resolve`] handles resolution, which the build shares to index each link
--- ([`internal.build.link_index`]). This module looks symbols up in the project's databases.

local Fs = require("cosmic.fs")
local Doc = require("cosmic.doc")
local link_resolve = require("internal.build.link_resolve")
local link_text = require("internal.cosmic.link_text")
local symbol_index = require("internal.build.symbol_index")
local String = require("cosmic.string")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the docs, examples, uses or links of the database it is handed.
local _ = require("internal.build.reads.all")

--- The byte positions of a link's brackets in a Markdown file: where its `[` and its `]` go.
local record Brackets
  open: integer
  close: integer
end

local record links
  --- What a file declares, used for resolution at a comment's line (`at`) and for linking plain spans
  --- (`module_level`, [`link_resolve.linkable`]). `parsed` is false for Teal that does not parse.
  record Known
    at: function(line: integer): link_text.Declared
    module_level: {string: boolean}
    parsed: boolean
    --- What every line sees (`everywhere` in [`link_text.Declarations`]), if the reader keeps it.
    everywhere?: {string: boolean}
  end

  --- What `check` and `rewrite` read from a Teal file, taken from a parse the caller already has (`facts`). Valid
  --- only for `source`.
  record Facts
    source: string
    blocks: {link_text.Block}
    known: Known
  end

  --- The result of `rewrite` for a file: its new text, and each span it linked as `file:line: link: ...`, with the
  --- file as named.
  record Rewritten
    mut source: string
    mut linked: mut {string}
    --- Whether a Markdown file's block of definitions changes.
    mut redefined: boolean
  end

  --- How [`links.check`] and [`links.rewrite`] read a file named `name`, of `kind`
  --- ([`internal.build.link_files.kind_of`]): its comments in blocks, and what it
  --- declares. Teal is read off the grammar's tree
  --- ([`internal.build.syntax_links`]).
  record Reader
    blocks: function(kind: string, source: string, name: string): {link_text.Block}
    declarations: function(kind: string, source: string, name: string): Known
  end

  check: function(reader: Reader, resolver: link_resolve.Resolver, file: string, absolute: string, kind: string,
                  source: string, facts?: Facts): {string}
  rewrite: function(reader: Reader, resolver: link_resolve.Resolver, file: string, absolute: string, kind: string,
                    source: string, facts?: Facts): Rewritten
end

local type Known = links.Known
local type Rewritten = links.Rewritten

--- Returns the file path from the root that `target` names: the file itself, or the file that declares its symbol.
local function file_of(target: link_resolve.Target): string
  return if target.kind == "symbol" then target.file else target.path end
end

--- Checks a link definition `link` in the file at the absolute path `absolute` when its label is a single code span
--- naming a symbol or file ([`link_resolve.meant`]). The label decides what the link names, so its target must be the
--- file the label names or the file that declares its symbol. Returns an error message if the target does not match,
--- or nil if it matches or for any other definition (whose target is checked as a path).
local function misdefined(resolver: link_resolve.Resolver, absolute: string, link: link_text.Link,
                          declared: function(): link_text.Declared): string?
  local named = link_text.shortcut_target(link.label or "")
  if named == nil or link.target:match("^%a[%w+.-]*:") ~= nil then
    return nil
  end
  local meant = link_resolve.meant(resolver, absolute, named, declared, true)
  if meant == nil then
    return nil
  end
  local expected = file_of(meant)
  local got, _ = link_resolve.resolve(resolver, absolute, link.target, declared, true)
  if got ~= nil and got.kind == "file" and got.path == expected then
    return nil
  end
  local what = if meant.kind == "symbol" then "declared in " else "the file " end
  return "the definition of " .. named .. " names " .. link.target .. ", but " .. named ..
    " is " .. what .. expected
end

--- Returns the prefix explaining that `link` is a definition no link in its block uses, shown before the reason its
--- target does not resolve. The line may be prose that starts with a bracket and a colon, so the message tells the
--- writer what it was read as.
local function unused_definition(link: link_text.Link): string
  return "`[" .. (link.label or "") .. "]: " .. link.target ..
    "` reads as a link definition (`[label]: target`) that no link uses, and "
end

--- Hint appended after an unused definition's failure, showing how to write literal brackets that are not a
--- definition.
local LITERAL_BRACKETS <const> = "; to write the brackets as text, put them in a code span or put a word before them"

--- Checks the links in `source`, a file of `kind` at the absolute path `absolute` read by `reader`. Returns a list of
--- problems, each formatted as `file:line: link: ...` with `file` as named, or an empty table if `source` has no
--- links or every link resolves to one thing.
function links.check(reader: links.Reader, resolver: link_resolve.Resolver, file: string, absolute: string,
                     kind: string, source: string, facts?: links.Facts): {string}
  if facts ~= nil and facts.source ~= source then
    facts = nil
  end
  local out: mut {string} = {}
  if not link_text.may_link(source) then
    return out
  end
  if kind == "markdown" then
    link_resolve.holds(resolver, absolute, source)
  end
  -- What the file declares, loaded once a link asks for it.
  local own: mut {Known} = {}
  if facts ~= nil then own[1] = facts.known end
  local blocks = if facts ~= nil then facts.blocks else reader.blocks(kind, source, file) end
  for _, block in ipairs(blocks) do
    local found = link_text.parse(block.text)
    -- Each label a reference of the block reads.
    local used: mut {string: boolean} = {}
    for _, link in ipairs(found) do
      if link.form == "reference" then used[link_text.label_key(link.label or "")] = true end
    end
    for _, link in ipairs(found) do
      local line = link.line + block.line - 1
      local function declared(): link_text.Declared
        local known: Known = own[1] or reader.declarations(kind, source, file)
        own[1] = known
        return known.at(line)
      end
      local wrong = if link.form == "definition" then misdefined(resolver, absolute, link, declared) else nil end
      if wrong ~= nil then
        out[#out + 1] = file .. ":" .. tostring(line) .. ": link: " .. wrong
      -- A reference's target is checked where its definition is.
      elseif link.form ~= "reference" then
        local target, problem = link_resolve.resolve(resolver, absolute, link.target, declared,
          link.form ~= "shortcut")
        -- No problem named: a symbol not checked ([`Context.unbuilt`]).
        if target == nil and problem ~= "" then
          local failed = link.target .. " does not resolve (" .. problem .. ")"
          if link.form == "definition" and used[link_text.label_key(link.label or "")] ~= true then
            failed = unused_definition(link) .. failed .. LITERAL_BRACKETS
          end
          out[#out + 1] = file .. ":" .. tostring(line) .. ": link: " .. failed
        end
      end
    end
  end
  return out
end

--- A block of definitions `fix` writes at the end of a Markdown file,
--- one line each: `` [`x`]: path ``.
local definition_line = "^%[(`+[^`]+`+)%]:[ \t]+(%S+)[ \t]*$"

--- Returns line `number` of `lines`, asserting that it exists.
local function line_at(lines: {string}, number: integer): string
  return (assert(lines[number], "a line number is one of the lines"))
end

--- Splits a Markdown file `text` before the block of definitions at its end (`definition_line`, each label a code
--- span), including trailing blank lines. Returns the body and the block, or "" for the block if there is none.
local function split_definitions(text: string): string, string
  local lines: mut {string} = {}
  for line in String.lines(text) do
    lines[#lines + 1] = line
  end
  if lines[#lines] == "" then lines[#lines] = nil end
  local last = #lines
  while last > 0 and line_at(lines, last):match("^%s*$") ~= nil do last = last - 1 end
  local first = last + 1
  while first > 1 and line_at(lines, first - 1):match(definition_line) ~= nil do
    first = first - 1
  end
  if first > last or (first > 1 and line_at(lines, first - 1):match("^%s*$") == nil) then
    return text, ""
  end
  return table.concat(lines, "\n", 1, first - 1), table.concat(lines, "\n", first, last)
end

--- Rewrites `source`, a file of `kind` at the absolute path `absolute`, turning each plain code span matched by
--- [`link_resolve.linkable`] into a shortcut link (`` `x` `` to `` [`x`] ``). [`link_resolve.linkable`] defines the
--- matching rule, and [`link_text.plain_spans`] selects the candidate spans. A span stays as written if a definition
--- in its block already uses its label, or if, in Markdown, two spans with the same label would resolve to different
--- targets. Teal that does not parse is left as it is.
---
--- GitHub shows a shortcut with no definition as plain text, so a Markdown file also gets a sorted block of
--- definitions at its end. The block has one definition for each code-span label used by the file's shortcuts that
--- names a symbol or a file in the tree ([`link_resolve.meant`]). Its target is the path, from the file's directory,
--- of the file the label names or the file that declares its symbol. The block is rewritten whole each time: unused
--- definitions are removed, and a definition that names a different file than its label is corrected.
function links.rewrite(reader: links.Reader, resolver: link_resolve.Resolver, file: string, absolute: string,
                       kind: string, source: string, facts?: links.Facts): Rewritten
  local out: Rewritten = { source = source, linked = {}, redefined = false }
  if source:find("`", 1, true) == nil then
    return out
  end
  if facts ~= nil and facts.source ~= source then
    facts = nil
  end
  -- What the file declares is read once a span could name something.
  local held: mut {Known} = {}
  if facts ~= nil then held[1] = facts.known end
  local function known(): Known
    local found = held[1]
    if found == nil then
      found = reader.declarations(kind, source, file)
      held[1] = found
    end
    return found
  end
  local function module_level(): {string: boolean} return known().module_level end
  local markdown = kind == "markdown"
  local asks_apart = resolver.context.apart
  local top = resolver.context.root .. "/"
  local apart = if asks_apart ~= nil and absolute:sub(1, #top) == top then asks_apart(absolute:sub(#top + 1)) else nil end
  local body, managed = source, ""
  if markdown then
    body, managed = split_definitions(source)
  end
  -- Each bracket to put in, by the byte it goes before.
  local inserts: mut {integer: string} = {}
  local by_label: mut {string: mut {Brackets}} = {}
  local label_target: mut {string: string} = {}
  local refused: mut {string: boolean} = {}
  local blocks = if facts ~= nil then facts.blocks else reader.blocks(kind, body, file) end
  for _, block in ipairs(blocks) do
    local defined: mut {string: boolean} = {}
    if block.text:find("]:", 1, true) ~= nil then
      for _, link in ipairs(link_text.parse(block.text)) do
        if link.form == "definition" then defined[link_text.label_key(link.label or "")] = true end
      end
    end
    local starts = block.starts or {}
    local spans = link_text.plain_spans(block.text)
    local block_lines: mut {string} = {}
    if kind == "c" and #spans > 0 then
      for line in String.lines(block.text) do
        block_lines[#block_lines + 1] = line
      end
    end
    for _, span in ipairs(spans) do
      local key = link_text.label_key(span.written)
      local start = starts[span.line] or 0
      local at = if start > 0 then start + span.column - 1 else 0 end
      -- A C header's `---` and `--` lines are the Teal declaration of
      -- its bindings ([`internal.build.gen_syscalls`]): their names are that
      -- declaration's, not the header's, so their spans stay as written.
      local teal_in_c = kind == "c" and (block_lines[span.line] or ""):match("^%s*%-%-") ~= nil
      if defined[key] ~= true and not teal_in_c and at > 0 and
          body:sub(at, at + #span.written - 1) == span.written then
        local function declared(): link_text.Declared
          return known().at(block.line + span.line - 1)
        end
        local target = link_resolve.linkable(resolver, absolute, span.content, declared, module_level,
          markdown)
        -- A file that also runs alone from a copy of some directories gains no link out of them: there it names nothing.
        if target ~= nil and target.kind ~= "declared" and apart ~= nil then
          local led, stays = file_of(target), false
          for _, directory in ipairs(apart) do
            stays = stays or String.starts_with(led, directory)
          end
          if not stays then target = nil end
        end
        if target ~= nil then
          local said = if target.kind == "declared" then target.name
            elseif target.kind == "file" then target.path
            else link_resolve.spelled({ module = target.module, symbol = target.symbol }) end
          if label_target[key] ~= nil and label_target[key] ~= said then
            refused[key] = true
          end
          label_target[key] = said
          local brackets: mut {Brackets} = by_label[key] or {}
          by_label[key] = brackets
          table.insert(brackets, { open = at, close = at + #span.written })
          inserts[at] = "["
          inserts[at + #span.written] = "]"
          out.linked[#out.linked + 1] = file .. ":" .. tostring(block.line + span.line - 1) ..
            ": link: " .. span.written .. " would link to " .. said
        end
      end
    end
  end
  -- Teal that does not parse is left as it is.
  local known_source = held[1]
  if known_source ~= nil and not known_source.parsed then
    return { source = source, linked = {}, redefined = false }
  end
  if markdown then
    for key in pairs(refused) do
      -- A label is refused only once it has been linked before.
      local brackets = assert(by_label[key], "a refused label was linked before")
      for _, pair in ipairs(brackets) do
        inserts[pair.open] = nil
        inserts[pair.close] = nil
      end
    end
    local kept: mut {string} = {}
    for _, line in ipairs(out.linked) do
      local written = line:match(": link: (`+[^`]+`+) would link to ")
      if written == nil or refused[link_text.label_key(written)] ~= true then
        kept[#kept + 1] = line
      end
    end
    out.linked = kept
  end
  local positions: mut {integer} = {}
  for at in pairs(inserts) do
    positions[#positions + 1] = at
  end
  table.sort(positions)
  local pieces: mut {string} = {}
  local from = 1
  for _, at in ipairs(positions) do
    pieces[#pieces + 1] = body:sub(from, at - 1)
    pieces[#pieces + 1] = assert(inserts[at], "the positions are the keys of inserts")
    from = at
  end
  pieces[#pieces + 1] = body:sub(from)
  local linked = table.concat(pieces)
  if not markdown then
    out.source = linked
    return out
  end

  -- The definitions needed by shortcuts in the linked text. An existing definition in the block whose label `meant`
  -- does not resolve is not rewritten here and is kept while a link uses it.
  local root = resolver.context.root
  local here = Fs.dirname(absolute):sub(#root + 2)
  local wanted: mut {string: string} = {}
  local labels: mut {string: string} = {}
  local human: mut {string: boolean} = {}
  local had: mut {string: link_text.Link} = {}
  for _, link in ipairs(link_text.parse(managed)) do
    if link.form == "definition" then had[link_text.label_key(link.label or "")] = link end
  end
  local shortcuts: mut {link_text.Link} = {}
  for _, link in ipairs(link_text.parse(linked)) do
    if link.form == "definition" then
      human[link_text.label_key(link.label or "")] = true
    elseif link.form == "shortcut" then
      shortcuts[#shortcuts + 1] = link
    end
  end
  for _, link in ipairs(shortcuts) do
    local key = link_text.label_key(link.text)
    if human[key] ~= true and labels[key] == nil then
      local previous = had[key]
      local previous_label = if previous ~= nil then previous.label else nil end
      local function declared(): link_text.Declared return known().at(link.line) end
      local meant = link_resolve.meant(resolver, absolute, link.target, declared, true)
      if meant ~= nil then
        labels[key] = link.text
        wanted[key] = link_resolve.relative_path(here, file_of(meant))
      elseif previous ~= nil and previous_label ~= nil then
        labels[key] = previous_label
        wanted[key] = previous.target
      end
    end
  end
  local keys: mut {string} = {}
  for key in pairs(wanted) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  local lines: mut {string} = {}
  for _, key in ipairs(keys) do
    -- `labels` and `wanted` are set together.
    local label = assert(labels[key], "a wanted target has its label")
    lines[#lines + 1] = "[" .. label .. "]: " .. assert(wanted[key], "a key listed is one of wanted")
  end
  local block = table.concat(lines, "\n")
  if block == managed and linked == body then
    return out
  end
  if block == "" then
    out.source = if managed == "" then linked else linked:gsub("%s+$", "") .. "\n" end
  else
    out.source = linked:gsub("%s+$", "") .. "\n\n" .. block .. "\n"
  end
  out.redefined = block ~= managed
  return out
end

--- Returns an index over the rows of `view` that `cosmic docs` shows, each from the database that owns its module.
--- Rows are loaded into memory as links ask for their module, because a file's few links name only a few of the
--- library's hundreds of modules.
local function index_of(view: Doc.View): symbol_index.Index?, string
  local held: mut {symbol_index.Held} = {}
  for index, db in ipairs(view.databases) do
    held[index] = { db = db, qualifier = "", public = view.public[index] == true }
  end
  return symbol_index.over(held)
end

--- Returns a context over the project at `root` as it is on disk, with symbols from the view returned by `open`. The
--- view is opened the first time a link asks for a symbol, so a file with no symbol links reads no database.
--- `unbuilt` returns why the view lacks the project's own code, or nil. Names are looked up in the view's rows held
--- in memory ([`internal.build.symbol_index`]).
function links.context(root: string, open: function(): Doc.View?, string,
                       unbuilt: function(): string?): link_resolve.Context
  local asked = symbol_index.asked(function(): symbol_index.Index?, string
    local opened, why = open()
    if opened == nil then return nil, why end
    return index_of(opened)
  end)
  return link_resolve.on_disk(root, asked.symbols, asked.member, unbuilt)
end

return links
