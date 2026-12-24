--- How the identities of the code hash the modules of their walks ([`internal.build.code_walk`]): by name and code text
--- ([`internal.build.code_text`]), so that a comment or layout moves no key. A module apart from internal.build.code_walk, which a test's
--- worker loads with no native module.

local AnalysisSchema = require("internal.build.analysis_schema")
local Hash = require("cosmic.hash")
local Store = require("cosmic.store")
local type Failure = require("cosmic.failure")
local type Sqlite = require("cosmic.sqlite")

--- The modules an identity names ([`code_hash.identity`]) and what says their code.
local record Named
  --- The modules, by name.
  names: {string}
  --- The hash of a module's code text ([`code_hash.text_hash`], [`code_hash.of`]); nil and "" for one with no source,
  --- and nil and why for one the identity may not leave out (a module a binary holds without its source).
  hash: function(name: string): string?, string
  --- What the identity holds before the modules (the analyzer's runtime basis) and after them (the core's image), if
  --- anything.
  head?: string
  tail?: string
  --- Whether a module with no source names the binary whole ([`code_hash.whole`]) rather than being left out.
  whole?: boolean
end

local record code_hash
  --- Where an identity reads the code it names, as [`Store.source`] and [`Store.requires`] read the running binary's:
  --- a module's source, a declaration's ahead of a module's of the same name, nil and "" for a name with none, nil and
  --- why for one the identity may not leave out (a module held without its source); and what a module requires.
  record Reader
    source: function(name: string): string?, string
    requires: function(name: string): ({string}) | (nil, Failure)
  end

  --- The code the running binary carries, read through `source` and `withheld` ([`Store.source`] and
  --- [`Store.withheld`], which a caller names, so that it declares the text it reads, internal/build/reads/) and
  --- [`Store.requires`].
  carried: function(source: function(name: string): (string) | (nil, Failure),
                    withheld: function(name: string): (string | false) | (nil, Failure)): Reader

  --- The code the working database `db` stages: a module's requires among the planned modules (every input but a
  --- declaration), as the binary a build writes from it records them, but read from its tokens ([`internal.build.code_text`]'s
  --- `requires`) and not from the rows of a parse, so that a tree not yet parsed says the same of itself as a parsed one;
  --- and its source as the binary carries it: the tree's text, or, for a template or a C header, the Teal the build
  --- made from it (`derived`). Of two files of one import path, which a build refuses, it reads the first by name.
  --- A reader is for one state of the database: it finds the files once.
  staged: function(db: Sqlite.Handle): Reader

  --- What names the lexer this process runs, which the rows `lexed_code` keeps are of: the image hash of the
  --- running tool and its internal.build.code_text ([`code_hash.lexer_key`]). Nil in a boot, which keeps none. A field, so that
  --- a test can name a lexer of its own.
  mut lexed_by: function(): string?

  --- The identity of the code of `named.names`: a hash of `named.head`, then a line of each module's name and
  --- the hash of its code text, in the order of the names, then `named.tail`, so an edit to a comment or to layout moves
  --- none. A module with no source (a native module) is left out, or where `named.whole` is set names the
  --- binary whole ([`code_hash.whole`]). Nil and why where `named.hash` refuses a module.
  identity: function(named: Named): string?, string

  --- The identity of a binary that carries no source to name its code by: `binary` and its boot hash, which is
  --- every such binary's own, or `binary ` alone in a boot, which has none.
  whole: function(): string

  --- The hash of `source`'s code text ([`internal.build.code_text`]), as a module at `path`: what [`code_hash.identity`] names a
  --- module by, and what [`internal.build.identity`] keeps in `lexed_code` for each.
  text_hash: function(source: string, path: string): string

  --- A `hash` for [`code_hash.identity`] that reads each module through `source`: the [`code_hash.text_hash`] of the
  --- text it returns, and nil and its reason where it returns none.
  of: function(source: function(name: string): string?, string): (function(name: string): string?, string)
end

function code_hash.carried(source: function(name: string): (string) | (nil, Failure),
                           withheld: function(name: string): (string | false) | (nil, Failure)): code_hash.Reader
  return {
    source = function(name: string): string?, string
      local text, _ = source(name)
      if text ~= nil then return text, "" end
      local held, trouble = withheld(name)
      if held == nil then return nil, tostring(trouble) end
      if held is string then return nil, held end
      return nil, ""
    end,
    requires = Store.requires,
  }
end

--- A module the working database stages: its file, and what it requires, a line each, where `lexed_code` keeps it.
local record Staged
  file: string
  requires: string?
end

function code_hash.staged(db: Sqlite.Handle): code_hash.Reader
  -- A walk asks of each module it reaches: one query names every module's file, where a query a module by its path
  -- would read `inputs` as many times. An edge to a declaration is none: the binary's `imports` holds an edge between
  -- planned modules alone.
  local modules: mut {string: Staged} = {}
  local declarations: mut {string: string} = {}
  local listed = false
  local function list(): Failure?
    if listed then return nil end
    local rows, trouble = db:rows("SELECT i.path, l.requires, i.file, " .. AnalysisSchema.declaration("i.kind") ..
        " FROM inputs i LEFT JOIN lexed_code l ON l.source_hash = i.source_hash AND l.by = ?1 ORDER BY i.file DESC",
      { { text = code_hash.lexed_by() or "" } })
    if rows == nil then return trouble end
    for _, row in ipairs(rows) do
      if row:integer(4) == 1 then
        declarations[row:text(1)] = row:text(3)
      else
        modules[row:text(1)] = { file = row:text(3), requires = row:as_text(2) }
      end
    end
    listed = true
    return nil
  end
  local function source_of(file: string): string?, Failure?
    local rows, trouble = db:rows("SELECT source FROM inputs WHERE file = ?1", { { text = file } })
    if rows == nil then return nil, trouble end
    local row = rows[1]
    if row == nil then return nil, nil end
    return row:text(1), nil
  end
  local function requires_of(name: string, module: Staged): ({string}) | (nil, Failure)
    local names: mut {string} = {}
    local kept = module.requires
    if kept ~= nil then
      for required in kept:gmatch("[^\n]+") do
        names[#names + 1] = required
      end
      return names
    end
    local text, trouble = source_of(module.file)
    if trouble ~= nil then return nil, trouble end
    if text == nil then return names end
    return require("internal.build.code_text").requires(text, name) or names
  end
  return {
    source = function(name: string): string?, string
      local list_trouble = list()
      if list_trouble ~= nil then return nil, tostring(list_trouble) end
      local module = modules[name]
      local file = declarations[name] or (if module ~= nil then module.file else nil end)
      if file == nil then return nil, "" end
      local text, trouble = source_of(file)
      if trouble ~= nil then return nil, tostring(trouble) end
      return text, ""
    end,
    requires = function(name: string): ({string}) | (nil, Failure)
      local list_trouble = list()
      if list_trouble ~= nil then return nil, list_trouble end
      local out: mut {string} = {}
      local module = modules[name]
      if module == nil then return out end
      local names, trouble = requires_of(name, module)
      if names == nil then return nil, trouble end
      local seen: mut {string: boolean} = {}
      for _, required in ipairs(names) do
        if modules[required] ~= nil and seen[required] ~= true then
          seen[required] = true
          out[#out + 1] = required
        end
      end
      table.sort(out)
      return out
    end,
  }
end

-- The lexer is the seed's (lang/lexer.tl is in internal/build/seed.txt), which the image hash covers, and internal.build.code_text, which
-- is not: the key is both, the image hash and the hash of the running tool's own internal.build.code_text bytecode. A rebuild
-- that changes neither lexes alike, so its cached code hashes stand. The boot hash, which moves with every module of
-- the tool, threw them all away at each rebuild, and each lexed the compiler's three hundred modules again.
--- The key of a lexer ([`code_hash.lexed_by`]) of the tool's image hash and its internal.build.code_text bytecode: nil where
--- either is missing, since a key without it would stand for any lexer, and no cached code hash is then taken.
function code_hash.lexer_key(image?: string, code_text?: string): string?
  if image == nil or code_text == nil then return nil end
  return image .. " " .. Hash.hex_sha256(code_text)
end

local lexer_key: string? = nil
code_hash.lexed_by = function(): string?
  if lexer_key == nil then
    local code_text, _ = Store.bytecode("internal.build.code_text")
    lexer_key = code_hash.lexer_key(Store.meta("image_hash"), code_text)
  end
  return lexer_key
end

function code_hash.whole(): string
  return "binary " .. (Store.meta("boot_hash") or "")
end

function code_hash.text_hash(source: string, path: string): string
  -- Required here: a run whose identities its binary's stamps hold loads no lexer.
  return Hash.hex_sha256(require("internal.build.code_text").of(source, path))
end

function code_hash.of(source: function(name: string): string?, string): (function(name: string): string?, string)
  return function(name: string): string?, string
    local text, trouble = source(name)
    if text == nil then return nil, trouble end
    return code_hash.text_hash(text, name), ""
  end
end

function code_hash.identity(named: Named): string?, string
  local parts: mut {string} = { named.head or "" }
  local names: mut {string} = {}
  for _, name in ipairs(named.names) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local hash, trouble = named.hash(name)
    if hash ~= nil then
      parts[#parts + 1] = name .. " " .. hash
    elseif trouble ~= "" then
      return nil, trouble
    elseif named.whole == true then
      return code_hash.whole(), ""
    end
  end
  parts[#parts + 1] = named.tail or ""
  return Hash.hex_sha256(table.concat(parts, "\n")), ""
end

return code_hash
