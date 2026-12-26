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
      ['{"name":"a","workers":[{"name":"b"}]}'] = "one of `program` and `files`",
      ['{"name":"a","workers":[{"name":"b","program":"p","files":"f"}]}'] = "one of `program` and `files`",
      ['{"name":"a","workers":[{"name":"b","files":"f","secrets":[]}]}'] = "no program that",
      ['{"name":"a","workers":[{"name":"b","program":"p","html_handling":"none"}]}'] = "no files that",
      ['{"name":"a","workers":[{"name":"b","program":"p"},{"name":"b","files":"f"}]}'] = "two Workers",
      ['{"name":"a","workers":[{"name":"b","program":"p","secrets":["X"],"d1":{"X":"y"}}]}'] = "two things have the variable X",
      ['{"name":"a","workers":[{"name":"b","program":"p","variables":{"HOME":"y"}}]}'] = "gives the program HOME",
      ['{"name":"a","workers":[{"name":"b","program":"p","kv":{"X-Y":"y"}}]}'] = "no name of a variable",
      ['{"name":"a","workers":[{"name":"b","program":"p","kv":{"X":"y\\""}}]}'] = "a name of a store",
  }) do
    local none, said = definition.check(assert(WRITTEN:strict():decode_into('{"app":' .. json .. "}")).app)
    assert(none == nil and tostring(said):find(why, 1, true) ~= nil, json .. ": " .. tostring(said))
  end
end
