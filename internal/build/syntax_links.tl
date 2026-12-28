--- Link checks for `cosmic fix` using [`lang.parser`]. This module provides a [`Links.Reader`] that reads a Teal
--- file's comments and declarations from its syntax tree ([`internal.build.syntax_link_text`]), along with the
--- `check` and `rewrite` entry points that pass this reader to [`internal.build.links`]. Other file kinds (Markdown,
--- C, Zig) are read through [`internal.build.link_files`].
---
--- A Teal file that does not parse declares nothing and is not rewritten. Its comments are still checked, because
--- they are lexed whatever the file holds.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local LinkText = require("internal.cosmic.link_text")
local Links = require("internal.build.links")
local Node = require("lang.syntax_node")
local Scopes = require("lang.scopes")
local SyntaxLinkText = require("internal.build.syntax_link_text")
local link_files = require("internal.build.link_files")
local link_resolve = require("internal.build.link_resolve")

local record SyntaxLinks
  --- The data [`facts`] extracts from a Teal source. `blocks` holds its comment blocks, `lines` maps each block line
  --- to its visible [`LinkText.Declared`] (which lines may share), `module_level` holds names declared only at the
  --- top level, and `everywhere` holds names visible to every comment (which each line's names inherit).
  record Settled
    blocks: {LinkText.Block}
    lines: {integer: LinkText.Declared}
    module_level: {string: boolean}
    everywhere: {string: boolean}
  end

  --- Returns the facts of the Teal `source` for `check` and `rewrite`, given its tree `chunk` and resolved names
  --- `scoped` ([`Node.scope`]).
  facts: function(chunk: Ast.Chunk, scoped: Scopes.Scoped, source: string): Links.Facts

  --- Returns the data [`facts`] extracts from `chunk` in a form that a memo can store
  --- ([`internal.build.fix.read_memo`]).
  settled: function(chunk: Ast.Chunk, scoped: Scopes.Scoped): Settled

  --- Returns the facts of `source` from what [`settled`] read.
  facts_of: function(settled: Settled, source: string): Links.Facts

  --- Returns the link errors in `source` using [`Links.check`], reading Teal files from their syntax trees.
  check: function(resolver: link_resolve.Resolver, file: string, absolute: string, kind: string, source: string,
                  facts?: Links.Facts): {string}

  --- Rewrites plain code spans in `source` into links using [`Links.rewrite`], reading Teal files from their syntax
  --- trees.
  rewrite: function(resolver: link_resolve.Resolver, file: string, absolute: string, kind: string, source: string,
                    facts?: Links.Facts): Links.Rewritten
end

--- What a Teal source that does not parse declares: nothing.
local nothing: LinkText.Declared = { names = {}, aliases = {} }

local reader: Links.Reader = {
  blocks = function(kind: string, source: string, name: string): {LinkText.Block}
    if kind == "teal" then
      return LinkText.blocks_of(SyntaxLinkText.comments_of(Lexer.lex(source, name).tokens))
    end
    return link_files.blocks(kind, source)
  end,
  declarations = function(kind: string, source: string, name: string): Links.Known
    if kind == "teal" then
      local chunk, _ = Node.parse(source, name)
      if chunk == nil then
        return { at = function(_: integer): LinkText.Declared return nothing end, module_level = {}, parsed = false }
      end
      local found = SyntaxLinkText.declarations(chunk, Node.scope(chunk, name))
      return { at = found.at, module_level = found.module_level, parsed = true }
    end
    local found = link_files.declarations(kind, source)
    return { at = found.at, module_level = found.module_level, parsed = true }
  end,
}

function SyntaxLinks.settled(chunk: Ast.Chunk, scoped: Scopes.Scoped): SyntaxLinks.Settled
  local found = SyntaxLinkText.declarations(chunk, scoped)
  local blocks = LinkText.blocks_of(SyntaxLinkText.comments_of(chunk.tokens))
  -- Resolves what each comment line sees now, for every line in a block where a link or code span can appear.
  -- `found.at` would retain the tree and its scopes until the first comment asked, and `cosmic fix` keeps the facts
  -- of every file in the tree. internal/build/links_memory_test.tl holds a file's facts to a budget that the tree far
  -- exceeds.
  local lines: mut {integer: LinkText.Declared} = {}
  for _, block in ipairs(blocks) do
    local _, breaks = block.text:gsub("\n", "")
    for line = block.line, block.line + breaks do
      if lines[line] == nil then
        lines[line] = found.at(line)
      end
    end
  end
  return { blocks = blocks, lines = lines, module_level = found.module_level, everywhere = found.everywhere or {} }
end

function SyntaxLinks.facts_of(settled: SyntaxLinks.Settled, source: string): Links.Facts
  local lines = settled.lines
  return {
    source = source,
    blocks = settled.blocks,
    known = {
      at = function(line: integer): LinkText.Declared
        local seen = lines[line]
        if seen == nil then
          error("line " .. tostring(line) .. " is outside every comment block, whose lines alone have their scope settled " ..
              "(internal/build/links.tl asks only for a line a link or a code span stands on)")
        end
        return seen
      end,
      module_level = settled.module_level,
      parsed = true,
    },
  }
end

function SyntaxLinks.facts(chunk: Ast.Chunk, scoped: Scopes.Scoped, source: string): Links.Facts
  return SyntaxLinks.facts_of(SyntaxLinks.settled(chunk, scoped), source)
end

function SyntaxLinks.check(resolver: link_resolve.Resolver, file: string, absolute: string, kind: string,
                           source: string, facts?: Links.Facts): {string}
  return Links.check(reader, resolver, file, absolute, kind, source, facts)
end

function SyntaxLinks.rewrite(resolver: link_resolve.Resolver, file: string, absolute: string, kind: string,
                             source: string, facts?: Links.Facts): Links.Rewritten
  return Links.rewrite(reader, resolver, file, absolute, kind, source, facts)
end

return SyntaxLinks
