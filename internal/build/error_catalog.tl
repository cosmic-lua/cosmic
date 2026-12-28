--- The rule behind every code the checker emits, as one table of rows and as rows of the build database's `catalog`.
---
--- Codes are emitted by the lexer, parser, scope builder, and generator ([`lang.syntax_codes`] holds the rows for
--- these four), declaration lowering ([`lang.declarations`]), checker expressions and flow ([`lang.check_codes`]),
--- and build refusals ([`lang.build_codes`]). Each module lists its codes, and [`ErrorCatalog.problems`] reports any
--- code with no row, any row that names no code, or any row missing part of the rule.
---
--- [`ErrorCatalog.insert`] writes one row per code to the `catalog` table ([`internal.build.schema`]) with kind
--- `code`, the emitting module as `module`, and the code as `symbol`, so `cosmic docs <code>` ([`cosmic.doc`]) prints
--- the rule, why the language holds it, and the fix. The `message` column is left NULL because guidance for uncaught
--- run-time errors ([`cosmic.errors`]) matches only that column, and a code's text is not a message from a running
--- program.
---
--- For every compile, [`internal.build.writer`] writes these rows into the projection after the extracted rows
--- ([`internal.build.importer`]'s [`Result.catalog`]). The compile's keys hold the code that compiles, so the
--- rows belong to that compile.
local BuildCodes = require("lang.build_codes")
local Codes = require("lang.check_codes")
local Codegen = require("lang.codegen")
local Declarations = require("lang.declarations")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Scopes = require("lang.scopes")
local Sqlite = require("cosmic.sqlite")
local SyntaxCodes = require("lang.syntax_codes")
local bind = require("internal.build.bind")
local plural = require("lang.plural")

local record ErrorCatalog
  --- What emits a code.
  enum Stage
    "lexer"
    "parser"
    "scopes"
    "generator"
    "declarations"
    "checker"
    "build"
  end

  --- A code and the rule behind it.
  record Row
    code: string
    stage: Stage
    rule: string
    why: string
    fix: string
    --- The module that emits the code, and the file of its row.
    module: string
    file: string
  end

  --- A code that can be emitted and the stage that finds it first.
  record Emitted
    code: string
    stage: Stage
  end

  --- Returns every code that can be emitted, in the order the stages run: the lexer, parser, scope builder,
  --- declarations, checker, generator and build. A code a user sees in `(code)` is one of these. [`lang.relation`]'s
  --- `Code` names the reason inside a refusal's message and is not an error code. A code that two stages emit
  --- (`float_key`, from declarations and the checker) is listed once, under the first stage.
  emitted: function(): {Emitted}

  --- Returns the rows for the codes that can be emitted, in the order of `emitted`. A code with no row is omitted.
  rows: function(): {Row}

  --- Returns one line for each problem with `rows` against `emitted`: a code with no row, a row for a code nothing
  --- emits, a code with two rows, and a row whose rule, why or fix is empty. Returns an empty table if there are no
  --- problems.
  check: function(emitted: {Emitted}, rows: {Row}): {string}

  --- Returns the result of [`ErrorCatalog.check`] on the codes the checker emits and the rows its catalogs hold.
  problems: function(): {string}

  --- Returns the text of `row` as `cosmic docs` shows it under its heading: what emits the code, then its rule, why
  --- and fix.
  text: function(row: Row): string

  --- Writes a row per code to the `catalog` table of `db` (in the attached schema `schema`, or `""` for the main
  --- schema) in the order of `rows`, and returns the number of rows written. The caller rebuilds the `catalog_fts`
  --- index ([`internal.build.schema`]'s `rebuild`) once the table is filled.
  insert: function(db: Sqlite.Handle, schema: string): integer?, string
end

--- The module that emits the codes of a stage and the file that holds their rows.
local record Home
  module: string
  file: string
end

local function home_of(stage: ErrorCatalog.Stage): Home
  if stage == "lexer" then
    return { module = "lang.lexer", file = "lang/syntax_codes.tl" }
  elseif stage == "parser" then
    return { module = "lang.parser", file = "lang/syntax_codes.tl" }
  elseif stage == "scopes" then
    return { module = "lang.scopes", file = "lang/syntax_codes.tl" }
  elseif stage == "generator" then
    return { module = "lang.codegen", file = "lang/syntax_codes.tl" }
  elseif stage == "declarations" then
    return { module = "lang.declarations", file = "lang/declarations.tl" }
  elseif stage == "checker" then
    return { module = "lang.check", file = "lang/check_codes.tl" }
  end
  return { module = "lang.build_codes", file = "lang/build_codes.tl" }
end

--- Returns the label for what emits `row`'s code.
local function words_of(row: ErrorCatalog.Row): string
  if row.stage == "lexer" then
    return "lexer error"
  elseif row.stage == "parser" then
    return "syntax error"
  elseif row.stage == "scopes" then
    return "scope error"
  elseif row.stage == "generator" then
    return "generator refusal"
  elseif row.stage == "declarations" then
    return "declaration error"
  elseif row.stage == "checker" then
    return "type error"
  end
  return "build refusal"
end

function ErrorCatalog.emitted(): {ErrorCatalog.Emitted}
  local out: mut {ErrorCatalog.Emitted} = {}
  local seen: mut {string: boolean} = {}
  local function add(code: string, stage: ErrorCatalog.Stage)
    if seen[code] ~= true then
      seen[code] = true
      out[#out + 1] = { code = code, stage = stage }
    end
  end
  for _, code in ipairs(Lexer.codes) do
    add(code, "lexer")
  end
  for _, code in ipairs(Parser.codes) do
    add(code, "parser")
  end
  for _, code in ipairs(Scopes.codes) do
    add(code, "scopes")
  end
  for _, code in ipairs(Declarations.codes) do
    add(code, "declarations")
  end
  for _, code in ipairs(Codes.codes) do
    add(code, "checker")
  end
  for _, code in ipairs(Codegen.codes) do
    add(code, "generator")
  end
  for _, code in ipairs(BuildCodes.codes) do
    add(tostring(code), "build")
  end
  return out
end

--- Returns an [`ErrorCatalog.Row`] for a catalog entry.
local function row_of(code: string, stage: ErrorCatalog.Stage, rule: string, why: string, fix: string): ErrorCatalog.Row
  local home = home_of(stage)
  return {
    code = code, stage = stage, rule = rule, why = why, fix = fix, module = home.module, file = home.file,
  }
end

--- Returns every row from the catalogs, with the stage its module emits it in.
local function all_rows(): {ErrorCatalog.Row}
  local out: mut {ErrorCatalog.Row} = {}
  for _, r in ipairs(SyntaxCodes.lexer) do
    out[#out + 1] = row_of(tostring(r.code), "lexer", r.rule, r.why, r.fix)
  end
  for _, r in ipairs(SyntaxCodes.parser) do
    out[#out + 1] = row_of(tostring(r.code), "parser", r.rule, r.why, r.fix)
  end
  for _, r in ipairs(SyntaxCodes.scopes) do
    out[#out + 1] = row_of(tostring(r.code), "scopes", r.rule, r.why, r.fix)
  end
  for _, r in ipairs(SyntaxCodes.generator) do
    out[#out + 1] = row_of(tostring(r.code), "generator", r.rule, r.why, r.fix)
  end
  local declared: mut {string: boolean} = {}
  for _, r in ipairs(Declarations.catalog) do
    declared[tostring(r.code)] = true
    out[#out + 1] = row_of(tostring(r.code), "declarations", r.rule, r.why, r.fix)
  end
  -- The checker's catalog duplicates rows for codes that declarations also emit; keep only the declarations' row.
  for _, r in ipairs(Codes.catalog) do
    if declared[tostring(r.code)] ~= true then
      out[#out + 1] = row_of(tostring(r.code), "checker", r.rule, r.why, r.fix)
    end
  end
  for _, r in ipairs(BuildCodes.catalog) do
    out[#out + 1] = row_of(tostring(r.code), "build", r.rule, r.why, r.fix)
  end
  return out
end

function ErrorCatalog.rows(): {ErrorCatalog.Row}
  local by_code: mut {string: ErrorCatalog.Row} = {}
  for _, r in ipairs(all_rows()) do
    if by_code[r.code] == nil then
      by_code[r.code] = r
    end
  end
  local out: mut {ErrorCatalog.Row} = {}
  for _, e in ipairs(ErrorCatalog.emitted()) do
    local r = by_code[e.code]
    if r ~= nil then
      out[#out + 1] = r
    end
  end
  return out
end

function ErrorCatalog.check(emitted: {ErrorCatalog.Emitted}, rows: {ErrorCatalog.Row}): {string}
  local out: mut {string} = {}
  local codes: mut {string: boolean} = {}
  for _, e in ipairs(emitted) do
    codes[e.code] = true
  end
  local counts: mut {string: integer} = {}
  for _, r in ipairs(rows) do
    counts[r.code] = (counts[r.code] or 0) + 1
    if codes[r.code] ~= true then
      out[#out + 1] = r.code .. " has a row in " .. r.file .. " and nothing emits it"
    end
    if r.rule == "" then
      out[#out + 1] = r.code .. " has an empty rule in " .. r.file
    end
    if r.why == "" then
      out[#out + 1] = r.code .. " has an empty why in " .. r.file
    end
    if r.fix == "" then
      out[#out + 1] = r.code .. " has an empty fix in " .. r.file
    end
  end
  for _, e in ipairs(emitted) do
    local count = counts[e.code] or 0
    if count == 0 then
      out[#out + 1] = e.code .. " is emitted by " .. e.stage .. " and has no row"
    elseif count > 1 then
      out[#out + 1] = e.code .. " has " .. plural.count(count, "row")
    end
  end
  return out
end

function ErrorCatalog.problems(): {string}
  return ErrorCatalog.check(ErrorCatalog.emitted(), all_rows())
end

function ErrorCatalog.text(row: ErrorCatalog.Row): string
  return words_of(row) .. " of " .. row.module .. "\nrule: " .. row.rule .. "\nwhy: " .. row.why .. "\nfix: " .. row.fix
end

function ErrorCatalog.insert(db: Sqlite.Handle, schema: string): integer?, string
  local count = 0
  for _, r in ipairs(ErrorCatalog.rows()) do
    local ok, why = db:run(
      "INSERT INTO " .. schema .. "catalog (kind, module, symbol, message, text, file, line) VALUES ('code', ?1, ?2, NULL, ?3, ?4, 0)",
      { bind.text(r.module), bind.text(r.code), bind.text(ErrorCatalog.text(r)), bind.text(r.file) })
    if not ok then
      return nil, r.code .. ": " .. tostring(why)
    end
    count = count + 1
  end
  return count, ""
end

return ErrorCatalog
