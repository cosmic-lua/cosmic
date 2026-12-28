--- Content negotiation: picks the media type from a handler's offers that a request's Accept header prefers (RFC 9110
--- 12.5.1).
--- @computes

local Fields = require("cosmic.http.fields")

local record Negotiate
  --- One media range of an Accept header with its weight.
  record Range
    --- "text", or "*".
    kind: string
    --- "html", or "*".
    subtype: string
    --- The weight in thousandths, 0 to 1000.
    weight: integer
  end
end

local TOKEN <const> = Fields.TOKEN

--- Returns the media ranges of `header` in order, skipping any entry that is not a media range or has a non-numeric
--- weight. Never raises on `header`.
local function ranges_of(header: string): {Negotiate.Range}
  local out: mut {Negotiate.Range} = {}
  for piece in header:gmatch("[^,]+") do
    local media, rest = piece:match("^%s*([^;%s]+)(.*)$")
    if media ~= nil and rest ~= nil then
      local kind, subtype = media:lower():match("^(" .. TOKEN .. ")/(" .. TOKEN .. ")$")
      if kind ~= nil and subtype ~= nil and not (kind == "*" and subtype ~= "*") then
        local q = assert(Fields.params(rest, 1))["q"]
        -- A weight that is not a token ("0.5 y") is treated as absent, as a lenient reader does.
        local weight = if q ~= nil and Fields.token(q) then Fields.qvalue(q) else 1000 end
        if weight ~= nil then
          out[#out + 1] = { kind = kind, subtype = subtype, weight = weight }
        end
      end
    end
  end
  return out
end

--- Returns the weight that `ranges` give `offer`, using the most specific matching range (exact type, then `type/*`,
--- then `*/*`), or 0 if none matches.
local function weight_for(ranges: {Negotiate.Range}, offer: string): integer
  local kind, subtype = offer:lower():match("^(" .. TOKEN .. ")/(" .. TOKEN .. ")")
  if kind == nil then return 0 end
  local best, specificity = 0, -1
  for _, range in ipairs(ranges) do
    local level = -1
    if range.kind == kind and range.subtype == subtype then
      level = 2
    elseif range.kind == kind and range.subtype == "*" then
      level = 1
    elseif range.kind == "*" then
      level = 0
    end
    if level > specificity then
      best, specificity = range.weight, level
    elseif level == specificity and level >= 0 then
      best = math.max(best, range.weight)
    end
  end
  return best
end

--- Returns the offer in `offers` (listed best first) with the highest weight above 0 in `header`, breaking ties
--- toward the earlier offer. Returns the first offer if `header` is nil, empty, or has no media range with a valid
--- weight (treated as absent, as most servers do). Returns nil if `header` accepts none of `offers`.
function Negotiate.best(header: string?, offers: {string}): string?
  if header == nil or header:find("^%s*$") ~= nil then return offers[1] end
  local ranges = ranges_of(header)
  if #ranges == 0 then return offers[1] end
  local chosen: string? = nil
  local top = 0
  for _, offer in ipairs(offers) do
    local weight = weight_for(ranges, offer)
    if weight > top then
      chosen, top = offer, weight
    end
  end
  return chosen
end

return Negotiate
