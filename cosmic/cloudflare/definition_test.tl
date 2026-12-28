local definition = require("cosmic.cloudflare.definition")
local Shape = require("cosmic.shape")

--- An app, which the tests write as JSON.
local record Written
  app: definition.App
end
local WRITTEN <const> = Shape.record_of("Written")

local function test_what_cannot_be_is_refused_with_its_name()
  for json, why in pairs({
      ['{"name":"A","workers":[]}'] = "the app's name",
      ['{"name":"a","workers":[{"name":"b."}]}'] = "the Worker b.: its name",
      ['{"name":"a","workers":[{"name":"b"}]}'] = "either `program` or `files`",
      ['{"name":"a","workers":[{"name":"b","program":"p","files":"f"}]}'] = "either `program` or `files`",
      ['{"name":"a","workers":[{"name":"b","files":"f","secrets":[]}]}'] = "it has `files`, which cannot be used with",
      ['{"name":"a","workers":[{"name":"b","program":"p","html_handling":"none"}]}'] = "it has a `program`, which cannot be used with",
      ['{"name":"a","workers":[{"name":"b","program":"p"},{"name":"b","files":"f"}]}'] = "two Workers",
      ['{"name":"a","workers":[{"name":"b","program":"p","secrets":["X"],"d1":{"X":"y"}}]}'] = "two things have the variable X",
      ['{"name":"a","workers":[{"name":"b","program":"p","variables":{"HOME":"y"}}]}'] = "itself provides the variable HOME",
      ['{"name":"a","workers":[{"name":"b","program":"p","kv":{"X-Y":"y"}}]}'] = "not a valid variable name",
      ['{"name":"a","workers":[{"name":"b","program":"p","kv":{"X":"y\\""}}]}'] = "a store name has",
  }) do
    local none, said = definition.check(assert(WRITTEN:strict():decode_into('{"app":' .. json .. "}")).app)
    assert(none == nil and tostring(said):find(why, 1, true) ~= nil, json .. ": " .. tostring(said))
  end
end
