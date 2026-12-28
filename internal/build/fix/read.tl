--- Extracts what `cosmic fix` needs from a parsed Teal file so later steps do not parse it again: link facts,
--- functions compared by notes, and (when tree checks run) the file's requires and early returns.
--- [`internal.build.fix.read_memo`] caches each read by file path and text, salted by this module's code, so this
--- module loads only what a read runs.
local type Links = require("internal.build.links")
local ReadMemo = require("internal.build.fix.read_memo")
local String = require("cosmic.string")
local SyntaxAnalyzer = require("internal.build.syntax_analyzer")
local SyntaxLinks = require("internal.build.syntax_links")
local SyntaxNode = require("lang.syntax_node")
local known = require("internal.build.tree_checks.known")
local type Ast = require("lang.ast")
local type near = require("internal.build.fix.near")

local record FixRead
  --- Returns true if `near` compares functions in `file`. Excludes test, example and declaration files, which offer
  --- nothing to compare.
  compared: function(file: string): boolean

  --- Returns the candidates `near` compares for a file: each exported function or method with a doc comment,
  --- extracted from `chunk` ([`SyntaxAnalyzer.docs`]), the syntax tree of `text`.
  candidates_from: function(chunk: Ast.Chunk, text: string): {near.Candidate}

  --- Parses `source` as written and returns [`candidates_from`] it, or nil if `source` does not parse.
  written_candidates_of: function(source: string, file: string): {near.Candidate}?

  --- Extracts and returns what a run keeps from parsing `file`, recording link facts in `facts` and note candidates
  --- in `ready`. When `whole` is true (a run whose tree checks read every file), also extracts what those checks
  --- keep. `chunk` is the checker's tree of `source`, as written.
  off: function(file: string, chunk: Ast.Chunk, source: string, facts: mut {string: Links.Facts},
    ready: mut {string: {near.Candidate}}, whole: boolean): ReadMemo.Read

  --- Copies a read of `file` (`read`, produced by [`off`] or loaded from a memo) for `source` into the run's per-file
  --- tables. Populates `facts` only if it is given, because a read that links recall later does not need to be
  --- converted into facts.
  take: function(file: string, source: string, read: ReadMemo.Read, facts: mut {string: Links.Facts}?,
    ready: mut {string: {near.Candidate}})
end

function FixRead.compared(file: string): boolean
  return not String.ends_with(file, "_test.tl") and
    not String.ends_with(file, "_example.tl") and not String.ends_with(file, ".d.tl")
end

--- Returns the candidate `near` compares for an exported function or method with a doc comment, or nil if the entry
--- is skipped. Uses `signature` to detect a method written as a function with a leading `self` parameter.
local function candidate_of(exported: boolean, kind: string, text: string, signature: string, source_symbol: string,
                            line: integer): near.Candidate?
  if exported and (kind == "function" or kind == "method") and text ~= "" then
    return { source_symbol = source_symbol, text = text, line = line,
      method = kind == "method" or signature:find("^[^(]*%(%s*self%s*:") ~= nil }
  end
  return nil
end

function FixRead.candidates_from(chunk: Ast.Chunk, text: string): {near.Candidate}
  local candidates: mut {near.Candidate} = {}
  for _, entry in ipairs(SyntaxAnalyzer.docs(chunk, text)) do
    local found = candidate_of(entry.exported, entry.kind, entry.text, entry.signature, entry.source_symbol, entry.line)
    if found ~= nil then candidates[#candidates + 1] = found end
  end
  return candidates
end

function FixRead.written_candidates_of(source: string, file: string): {near.Candidate}?
  local chunk, _ = SyntaxNode.parse(source, file)
  if chunk == nil then return nil end
  return FixRead.candidates_from(chunk, source)
end

function FixRead.off(file: string, chunk: Ast.Chunk, source: string, facts: mut {string: Links.Facts},
                     ready: mut {string: {near.Candidate}}, whole: boolean): ReadMemo.Read
  local read: ReadMemo.Read = {
    settled = SyntaxLinks.settled(chunk, SyntaxNode.scope(chunk, file)),
    candidates = if FixRead.compared(file) then FixRead.candidates_from(chunk, source) else nil end,
  }
  if whole then
    -- What the tree checks keep of the parse goes into the memo too.
    known.parse(source, file, chunk)
    local kept = known.of(source, file)
    if kept ~= nil then read.requires, read.returns = kept.requires, kept.returns end
  end
  FixRead.take(file, source, read, facts, ready)
  return read
end

function FixRead.take(file: string, source: string, read: ReadMemo.Read, facts: mut {string: Links.Facts}?,
                      ready: mut {string: {near.Candidate}})
  if facts ~= nil then facts[file] = SyntaxLinks.facts_of(read.settled, source) end
  local candidates = read.candidates
  if candidates ~= nil then ready[file] = candidates end
  local requires = read.requires
  if requires ~= nil then
    known.keep(source, file, { requires = requires, returns = read.returns })
  end
end

return FixRead
