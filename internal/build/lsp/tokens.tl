--- What `cosmic lsp` ([`internal.build.lsp.session`]) says each part of a document is, for the editor to color: the spans of
--- [`cosmic.highlight`], which a text half typed has too, as the protocol's semantic tokens.

local Highlight = require("cosmic.highlight")
local lines = require("internal.build.lsp.lines")
local protocol = require("internal.build.lsp.protocol")

local record tokens
  --- The names of the token types.
  legend: protocol.SemanticTokensLegend
  --- The tokens of `text`, in the units of `encoding`.
  of: function(text: string, encoding: string): protocol.SemanticTokens
end

tokens.legend = {
  tokenTypes = { "comment", "enumMember", "function", "keyword", "number", "operator", "property", "string", "type" },
  tokenModifiers = {},
}

--- The number of each kind that Teal has in [`tokens.legend`]. The protocol has no type for a constant but a member of an enum.
local TYPES <const>: {Highlight.Kind: integer} = {
  comment = 0, constant = 1, ["function"] = 2, keyword = 3, number = 4, operator = 5, property = 6, string = 7, type = 8,
}

function tokens.of(text: string, encoding: string): protocol.SemanticTokens
  local data: mut {integer} = {}
  local split = lines.lines_of(text)
  local spans = Highlight.spans(text, "teal")
  local at = 1
  -- The line of the token before, from 1.
  local before = 1
  for n, line in ipairs(split.texts) do
    local start = split.starts[n] or 1
    -- Where the last token of this line starts, and where the text whose units are counted ends.
    local last, counted, units = 0, 1, 0
    while true do
      local span = spans[at]
      if span == nil or span.offset > start + #line then break end
      -- A token is on one line, so a string of several is a token on each.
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
