--- The code of a source without its comments or its layout: its tokens ([`lang.lexer`]), and where each begins a line,
--- which the parser reads too. Two sources with the same code text lex to the same tokens on the same breaks of line, so
--- they parse, compile and run alike, but for the lines a message or a traceback names. The identities of the code that
--- compiles ([`internal.build.identity`], [`internal.build.code_identity`]) hash it rather than the source, so that an edit to a comment of
--- the checker or of the build, a doc link fixed, moves none of them.

local Lexer = require("lang.lexer")

local record code_text
end

--- What one lexing of a source finds.
local record Read
  code: string
  requires?: {string}
end

--- What this process read of each source it lexed, by the source: a build hashes the same modules' code text for
--- several identities ([`internal.build.identity`], [`internal.build.code_identity`], [`internal.build.importer`]'s analyzer), and lexes each once.
--- It is let go once its sources and code texts come to `MEMO_BYTES`, so a long-lived process keeps no more than that.
local memo: mut {string:Read} = {}
local memo_bytes = 0
local MEMO_BYTES <const> = 64 * 1024 * 1024

--- The modules `tokens` requires ([`code_text.requires`]).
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

--- What `source` reads as, lexed again each time.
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

--- What `source` reads as, lexed once while the memo keeps it.
local function read(source: string, name: string): Read
  local kept = memo[source]
  if kept ~= nil then return kept end
  local made = lexed(source, name)
  -- The memo holds each source and its code text both.
  local size = #source + #made.code
  if size > MEMO_BYTES then return made end
  if memo_bytes + size > MEMO_BYTES then
    memo, memo_bytes = {}, 0
  end
  memo[source], memo_bytes = made, memo_bytes + size
  return made
end

--- The code text of `source`, named `name` in the lexer's errors: `code` and each token's bytes, each after a line
--- break where it begins a line below the end of the token before it, and after a space where it does not. A source
--- the lexer finds an error in is `source` and the source whole, so that what the lexer cannot read is never taken for
--- code it read.
function code_text.of(source: string, name: string): string
  return read(source, name).code
end

--- The modules `source` requires, in the order they stand, as its tokens alone say: each `require("m")`, `require "m"` and
--- `pcall(require, "m")`, the name in parentheses of its own or not, and [`cosmic.sqlite`] for a `local schema`. They are the ones the parser finds
--- ([`lang.parser`]), which refuses a `require` in any other form (`computed_require`, `require_value`), so a source it
--- refuses may name others here. A field or method of that name (`x.require`) is no require. Nil where the lexer finds an
--- error in the source.
function code_text.requires(source: string, name: string): {string}?
  return read(source, name).requires
end

return code_text
