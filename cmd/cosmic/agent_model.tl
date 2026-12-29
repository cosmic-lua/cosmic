--- Models that `cosmic agent model` offers: the `--model` names for providers with a key.

local Models = require("cosmic.agent.models")

local record Model
end

--- Maximum number of model names a refusal lists.
local MOST_LIKE <const> = 8

--- Returns the models for the providers in `signed`. `list` returns OpenRouter's models, or nil if they are
--- unavailable; if nil, the default OpenRouter model stands in.
function Model.rows(signed: {string}, list: function(): {string}?): {Models.Model}
  local out: mut {Models.Model} = {}
  for _, provider in ipairs(signed) do
    local named = Models.of(provider)
    table.move(named, 1, #named, #out + 1, out)
    if #named > 0 then continue end
    -- OpenRouter has no short names.
    for _, name in ipairs(list() or { Models.FIRST[provider]! }) do
      out[#out + 1] = { name = name, model = name, provider = provider }
    end
  end
  return out
end

--- Returns whether `rows` includes `name`. `name` may end with a colon suffix telling OpenRouter how to send it on.
function Model.has(rows: {Models.Model}, name: string): boolean
  local plain = name:match("^(.+/.+):[%w%-]+$") or name
  for _, row in ipairs(rows) do
    if row.name == name or row.name == plain then return true end
  end
  return false
end

--- Returns whether `rows` includes `model` from `provider`.
function Model.names(rows: {Models.Model}, model: string, provider: string): boolean
  for _, row in ipairs(rows) do
    if row.model == model and row.provider == provider then return true end
  end
  return false
end

--- Returns names in `rows` that contain `text`, formatted as suggestions when `text` matches no model, or "" if none
--- match.
function Model.like(rows: {Models.Model}, text: string): string
  local found: mut {string} = {}
  local more = 0
  local part = text:lower()
  for _, row in ipairs(rows) do
    if row.name:lower():find(part, 1, true) ~= nil or row.model:lower():find(part, 1, true) ~= nil then
      if #found < MOST_LIKE then found[#found + 1] = row.name else more = more + 1 end
    end
  end
  if #found == 0 then return "" end
  return table.concat(found, ", ") .. (if more > 0 then ", and " .. tostring(more) .. " more" else "" end)
end

return Model
