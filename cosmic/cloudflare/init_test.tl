local Cloudflare = require("cosmic.cloudflare")

local function test_what_cannot_be_is_refused_with_its_name()
  for json, why in pairs({
      ['{"name":"A","workers":[]}'] = "the app's name",
      ['{"name":"a","workers":[]}'] = "has no Worker",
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
      ['{"name":"a","workers":[{"name":"b","program":"p","copies":"two"}]}'] = "copies",
      ['{"name":"a","workers":[{"name":"b","program":"p","copy":"near"}]}'] = "copy",
      ["[]"] = "cloudflare: ",
  }) do
    local none, said = Cloudflare.decode(json)
    assert(none == nil and tostring(said):find(why, 1, true) ~= nil, json .. ": " .. tostring(said))
  end
end

local function test_an_app_is_read_whole()
  local app = assert(Cloudflare.decode('{"name":"a","workers":[{"name":"b","program":"cmd/b","copies":"near","variables":{"X":"y"}},{"name":"c","files":"out"}]}'))
  assert(app.workers[1]!.copies == "near" and app.workers[1]!.variables!["X"] == "y" and app.workers[2]!.files == "out")
end
