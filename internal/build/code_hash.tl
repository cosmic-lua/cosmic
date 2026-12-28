--- Hashes the modules of a code walk ([`internal.build.code_walk`]) by name and code text
--- ([`internal.build.code_text`]), so a comment or layout change moves no key. This module is separate from
--- internal.build.code_walk, because a test's worker loads internal.build.code_walk with no native module.

local AnalysisSchema = require("lang.analysis_schema")
local Hash = require("cosmic.hash")
local Store = require("cosmic.store")
local type Failure = require("cosmic.failure")
local type Sqlite = require("cosmic.sqlite")

--- The modules for [`code_hash.identity`] and how to hash their code.
local record Named
  --- The modules, by name.
  names: {string}
  --- Returns the hash of a module's code text ([`code_hash.text_hash`], [`code_hash.of`]). Returns nil and "" for a
  --- module with no source, or nil and an error message for a module the identity may not leave out (a module a
  --- binary holds without its source).
  hash: function(name: string): string?, string
  --- What the identity holds before the modules (the analyzer's runtime basis) and after them (the core's image), if
  --- anything.
  head?: string
  tail?: string
  --- If true, one module with no source makes the identity that of the whole binary ([`code_hash.whole`]). Otherwise
  --- that module is left out.
  whole?: boolean
end

local record code_hash
  --- Reads module sources and dependencies for an identity, as [`Store.source`] and [`Store.requires`] read the
  --- running binary's. `source` returns a module's source, preferring a declaration over a module of the same name.
  --- It returns nil and "" for a name with no source, or nil and an error message for a module the identity may not
  --- leave out (a module held without its source). `requires` returns the modules a module requires.
  record Reader
    source: function(name: string): string?, string
    requires: function(name: string): ({string}) | (nil, Failure)
  end

  --- Returns a reader for the code the running binary carries, using `source` and `withheld` ([`Store.source`] and
  --- [`Store.withheld`]) along with [`Store.requires`]. The caller passes `source` and `withheld` so it declares the
  --- text it reads (internal/build/reads/).
  carried: function(source: function(name: string): (string) | (nil, Failure),
                    withheld: function(name: string): (string | false) | (nil, Failure)): Reader

  --- Returns a reader for the code staged in the working database `db`. A module's requires cover the planned modules
  --- (every input except a declaration), matching what a built binary records, but read from its tokens
  --- ([`internal.build.code_text`]'s `requires`) rather than parse rows so an unparsed tree matches a parsed one. A
  --- module's source matches what the binary carries: the tree's text, or, for a template or a C header, the Teal the
  --- build made from it (`derived`). If two files share one import path (which a build refuses), the reader uses the
  --- first by name. A reader is for one state of the database: it finds the files once.
  staged: function(db: Sqlite.Handle): Reader

  --- Returns the key for the lexer this process runs, which the rows in `lexed_code` belong to: the image hash of the
  --- running tool and its internal.build.code_text ([`code_hash.lexer_key`]). Returns nil in a boot, which keeps no
  --- rows. Exposed as a field so a test can name a lexer of its own.
  mut lexed_by: function(): string?

  --- Returns the code identity of `named.names`: a hash of `named.head`, each module's name and code-text hash on its
  --- own line sorted by name, and `named.tail`. Editing a comment or layout does not change the identity. A module
  --- with no source (a native module) is omitted. If `named.whole` is set, such a module instead makes the result the
  --- whole binary's identity ([`code_hash.whole`]). Returns nil and an error message if `named.hash` refuses a
  --- module.
  identity: function(named: Named): string?, string

  --- Returns the identity of a binary that carries no source: `binary` and its unique boot hash, or `binary ` alone
  --- during a boot, which has no boot hash.
  whole: function(): string

  --- Returns the hash of `source`'s code text ([`internal.build.code_text`]) as a module at `path`.
  --- [`code_hash.identity`] identifies each module by this hash, and [`internal.build.identity`] stores it in
  --- `lexed_code`.
  text_hash: function(source: string, path: string): string

  --- Returns a `hash` function for [`code_hash.identity`] that reads each module through `source`. It returns the
  --- [`code_hash.text_hash`] of the text `source` returns, or nil and the error message if `source` returns nil.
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

--- A module staged in the working database: its file and its required modules, one per line, when `lexed_code` stores
--- them.
local record Staged
  file: string
  requires: string?
end

function code_hash.staged(db: Sqlite.Handle): code_hash.Reader
  -- A walk queries each module it reaches. Fetching every module's file in one query avoids reading `inputs` once per
  -- module by path. Edges to declarations are omitted: the binary's `imports` only holds edges between planned
  -- modules.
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

-- The lexer combines the seed's lexer (lang/lexer.tl in internal/build/seed.txt, covered by the image hash) and
-- internal.build.code_text (which is not). The key pairs the image hash with the hash of the running tool's own
-- internal.build.code_text bytecode. A rebuild that changes neither lexes the same way, so its cached code hashes
-- remain valid. Using the boot hash, which changes with every module of the tool, would discard those hashes on each
-- rebuild and re-lex the compiler's three hundred modules.
--- Returns the lexer key ([`code_hash.lexed_by`]) from the tool's `image` hash and internal.build.code_text bytecode
--- (`code_text`). Returns nil if either is missing, because an incomplete key would match any lexer; no cached code
--- hash is used.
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
  -- Required here: a run whose identities are already in its binary's stamps loads no lexer.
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
