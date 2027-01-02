--- Extracts the code text of a source without its comments or layout: its tokens ([`lang.lexer`]) and where each
--- token begins a new line, which the parser also reads. Two sources with the same code text lex to the same tokens
--- on the same line breaks, so they parse, compile and run alike, except for line numbers in messages or tracebacks.
--- The compiler code identities ([`internal.build.identity`], [`internal.build.code_identity`]) hash code text rather
--- than raw source, so editing a comment or fixing a doc link in the checker or build does not change them.

local Lexer = require("lang.lexer")

local record code_text
end

--- What one lexing of a source finds.
local record Read
  code: string
  requires?: {string}
end

--- Cache of lexed results keyed by source string. A build hashes the same modules' code text for several identities
--- ([`internal.build.identity`], [`internal.build.code_identity`], [`internal.build.importer`]'s analyzer), and lexes
--- each once. The cache is cleared once its stored sources and code texts would exceed `MEMO_BYTES`, so a long-lived
--- process keeps no more than that.
local memo: mut {string:Read} = {}
local memo_bytes = 0
local MEMO_BYTES <const> = 64 * 1024 * 1024

--- Returns the modules `tokens` requires ([`code_text.requires`]).
local function required(tokens: Lexer.Tokens): {string}
  local kinds, texts, values = tokens.kind, tokens.text, tokens.value
  local found: mut {string} = {}
  for i = 1, Lexer.count(tokens) do
    local text = texts[i]
    if text == "require" and texts[i - 1] ~= "." and texts[i - 1] ~= ":" then
      local at = if texts[i + 1] == "," then i + 2 else i + 1 end
      while texts[at] == "(" do at = at + 1 end
      local module = values[at]
      if module ~= nil then found[#found + 1] = module end
    elseif text == "schema" and texts[i - 1] == "local" and kinds[i + 1] == "identifier" and
        (kinds[i + 2] == "string" or texts[i + 2] == "=") then
      found[#found + 1] = "cosmic.sqlite"
    end
  end
  return found
end

--- Lexes `source` each time and returns its code text and required modules.
local function lexed(source: string, name: string): Read
  local result = Lexer.lex(source, name)
  if #result.errors > 0 then return { code = "source\n" .. source } end
  local tokens = result.tokens
  local out: mut {string} = { "code" }
  local last = 0
  for i = 1, Lexer.count(tokens) do
    -- The end of the source is a token with no bytes, on whatever line the last break leaves it.
    local text = Lexer.text(tokens, i)
    if text ~= "" then
      out[#out + 1] = if Lexer.y(tokens, i) > last then "\n" else " " end
      out[#out + 1] = text
      last = Lexer.yend(tokens, i)
    end
  end
  return { code = table.concat(out), requires = required(tokens) }
end

--- Returns the code text of `source`, using `name` in lexer errors. It starts with `code`, followed by each token's
--- bytes preceded by a line break if the token begins on a later line than the previous token ended, or a space
--- otherwise. If the lexer finds an error, returns the word `source`, a line break and the whole of `source`, so
--- unreadable input is never mistaken for lexed code.
function code_text.of(source: string, name: string): string
  local kept = memo[source]
  if kept ~= nil then return kept.code end
  local made = lexed(source, name)
  -- The memo holds each source and its code text both.
  local size = #source + #made.code
  if size > MEMO_BYTES then return made.code end
  if memo_bytes + size > MEMO_BYTES then
    memo, memo_bytes = {}, 0
  end
  memo[source], memo_bytes = made, memo_bytes + size
  return made.code
end

--- Returns the modules `source` requires in order of appearance, based on tokens alone: each `require("m")`,
--- `require "m"`, and `pcall(require, "m")` (with or without extra parentheses around the name), plus
--- [`cosmic.sqlite`] for a `local schema`. These match what the parser finds ([`lang.parser`]), which rejects
--- `require` in any other form (`computed_require`, `require_value`), so a source the parser rejects may list other
--- names here. A field or method of that name (`x.require`) is ignored. Returns nil if the lexer finds an error in
--- `source`.
function code_text.requires(source: string, name: string): {string}?
  -- A build asks for the code text first. A program that only starts does not need it, and it takes longer than the names.
  local kept = memo[source]
  if kept ~= nil then return kept.requires end
  local result = Lexer.lex(source, name)
  return if #result.errors > 0 then nil else required(result.tokens) end
end

return code_text
