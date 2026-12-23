--- cosmic.web.login: the logins under way that a session holds.

local Login = require("cosmic.web.login")
local Secret = require("cosmic.web.secret")
local Session = require("cosmic.web.session")
local SessionCookie = require("cosmic.web.session.cookie")
local Web = require("cosmic.web")

--- What is under way at every key, beside who is logged in, stays within a signed cookie: the oldest at the key of a
--- new one go for it, and it is kept however long.
local function test_what_is_under_way_at_every_key_fits_the_cookie()
  local first, second = Login.pending("first", 600), Login.pending("second", 600)
  local token = ("n"):rep(43)
  local t = 1700000000
  local app = Web.app{
    routes = { Web.post("/", function(req: Web.Request): Web.Response
      local session = Session.of(req)
      session:set("_oidc", { claims = { iss = "https://id.example.com", sub = "user-1", name = ("a"):rep(100),
        email = ("e"):rep(100), picture = ("p"):rep(900) }, at = t })
      first:begin(session, "a" .. tostring(t) .. token, { user = ("u"):rep(64) }, t)
      local name = "b" .. tostring(t) .. token
      second:begin(session, name, { nonce = token, verifier = token, next = "/" .. ("a"):rep(400) }, t)
      assert(second:find(session, name, t) ~= nil)
      return Web.empty()
    end) },
    middleware = { Session.middleware{ store = SessionCookie.store{ keys = { Secret.generate() } } } },
  }
  local client = Web.test_client(app)
  client.scheme = "https"
  for _ = 1, 8 do
    assert(client:post("/").status == 204)
    t = t + 1
  end
end

--- What has lapsed at one key takes no room from a new one at another.
local function test_lapsed_logins_push_out_no_live_one()
  local old, new = Login.pending("old", 300), Login.pending("new", 600)
  local app = Web.app{
    routes = { Web.post("/", function(req: Web.Request): Web.Response
      local session = Session.of(req)
      for i = 1, 4 do
        old:begin(session, "old" .. tostring(i), { user = ("u"):rep(200) }, 1000 + i)
      end
      for i = 1, 4 do
        new:begin(session, "new" .. tostring(i), { next = ("n"):rep(200) }, 2000 + i)
      end
      for i = 1, 4 do
        assert(new:find(session, "new" .. tostring(i), 2004) ~= nil, i)
      end
      assert(session:get("old") == nil)
      return Web.empty()
    end) },
    middleware = { Session.middleware{ store = SessionCookie.store{ keys = { Secret.generate() } } } },
  }
  assert(Web.test_client(app):post("/").status == 204)
end
