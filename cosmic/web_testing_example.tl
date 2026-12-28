--- Worked examples for the test clients of [`cosmic.web`]. `cosmic docs` shows each example under the symbol it
--- demonstrates, and `cosmic test` runs them like any other test. See doc/design.md's `examples` table.

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local Web = require("cosmic.web")

--- [`Web.with_server`] serves on the worker's own loopback.
Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- An app's handler called in-process, with a query, a form and a JSON body.
--- The client writes the Content-Type each body needs.
function Example.test_client()
  local app = Web.app{ routes = {
    Web.get("/search", function(req: Web.Request): Web.Response
      local query = assert(req:query())
      return Web.text("for " .. (assert(query.by_name["q"])[1] or ""))
    end),
    Web.post("/echo", function(req: Web.Request): Web.Response
      return Web.text((req:header("content-type") or "") .. " " .. (req:text() or ""))
    end),
  } }
  local client = Web.test_client(app)
  local found = client:get("/search", { query = { q = "green tea" } })
  print(found.status, found:text()) -- 200  for green tea
  assert(found.status == 200 and found:text() == "for green tea")
  local form = client:post("/echo", { form = { name = "tea", size = "2" } })
  print(form:text()) -- application/x-www-form-urlencoded name=tea&size=2
  assert(form:text() == "application/x-www-form-urlencoded name=tea&size=2")
  local json = client:post("/echo", { json = { ids = Json.array({ 1, 2 }) } })
  print(json:text()) -- application/json {"ids":[1,2]}
  assert(json:text() == 'application/json {"ids":[1,2]}')
end

--- A client whose app opens something as it starts: the lifespan runs before
--- the function, and its cleanup after it.
function Example.with_client()
  local events: mut {string} = {}
  local app = Web.app{
    routes = { Web.get("/", function(_req: Web.Request): Web.Response
      events[#events + 1] = "request"
      return Web.empty()
    end) },
    lifespan = function(_app: Web.App): (Web.Shutdown) | (nil, Failure)
      events[#events + 1] = "open"
      return function() events[#events + 1] = "close" end
    end,
  }
  Web.with_client(app, function(client: Web.TestClient)
    events[#events + 1] = "test"
    assert(client:get("/").status == 204)
  end)
  print(table.concat(events, " ")) -- open test request close
  assert(table.concat(events, " ") == "open test request close")
end

--- The same app behind a real server, for what the in-process client cannot
--- see: here, the server's own refusal of bytes that are no request.
function Example.with_server()
  local app = Web.app{ routes = {
    Web.get("/", function(_req: Web.Request): Web.Response return Web.text("home") end),
  } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local home = assert(client:get("/"))
    print(home.status, home:text()) -- 200  home
    assert(home.status == 200 and home:text() == "home")
    local refused = assert(client:raw("NONSENSE\r\n\r\n"))
    print(refused.status) -- 400
    assert(refused.status == 400)
  end)
end

return Example
