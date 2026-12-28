--- Semantic tokens for `cosmic lsp` ([`internal.build.lsp.session`]) to send to an editor for syntax coloring.
--- Converts [`cosmic.highlight`] spans, which also work on half-typed text, into the protocol's semantic token
--- format.

local Highlight = require("cosmic.highlight")
local lines = require("internal.build.lsp.lines")
local protocol = require("internal.build.lsp.protocol")

local record tokens
  --- The names of the token types.
  legend: protocol.SemanticTokensLegend
  --- Returns the semantic tokens of `text`, in the units of `encoding`.
  of: function(text: string, encoding: string): protocol.SemanticTokens
end

tokens.legend = {
  tokenTypes = { "comment", "enumMember", "function", "keyword", "number", "operator", "property", "string", "type" },
  tokenModifiers = {},
}

--- The index in [`tokens.legend`] for each Teal kind. The protocol has no type for a constant except an enum member.
local TYPES <const>: {Highlight.Kind: integer} = {
  comment = 0, constant = 1, ["function"] = 2, keyword = 3, number = 4, operator = 5, property = 6, string = 7, type = 8,
}

function tokens.of(text: string, encoding: string): protocol.SemanticTokens
  local data: mut {integer} = {}
  local split = lines.lines_of(text)
  local spans = Highlight.spans(text, "teal")
  local at = 1
  -- 1-based line number of the previous token.
  local before = 1
  for n, line in ipairs(split.texts) do
    local start = split.starts[n] or 1
    -- Start of the previous token on this line, and the position past the text already counted.
    local last, counted, units = 0, 1, 0
    while true do
      local span = spans[at]
      if span == nil or span.offset > start + #line then break end
      -- Each token stays on one line, so a multi-line string becomes one token per line.
      local first, stop = math.max(span.offset - start + 1, 1), math.min(span.offset + span.length - start, #line)
      local type_of = TYPES[span.kind]
      if type_of ~= nil and stop >= first then
        units = units + lines.units(line:sub(counted, first - 1), encoding)
        local length = lines.units(line:sub(first, stop), encoding)
        for _, number in ipairs({ n - before, units - last, length, type_of, 0 }) do
          data[#data + 1] = number
        end
        before, last, counted, units = n, units, stop + 1, units + length
      end
      if span.offset + span.length > start + #line + 1 then break end
      at = at + 1
    end
  end
  return { data = data }
end

return tokens
