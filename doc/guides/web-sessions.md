# web sessions

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

A session is a small JSON object kept for a browser: a name it gave, a
message to show once, who it is logged in as. [`cosmic.web`] provides
one session interface backed by two stores. This guide builds `visits`,
a small app that greets a visitor and logs one in, then tests both
stores. It starts from an empty directory and needs only what [web
apps](web.md) says about routes and the test client.

## the handle

[`Session.middleware`] reads the cookie lazily: a request that never
touches the session sends no cookie, and one that only reads sends none
either. A handler gets the handle with [`Session.of`] and uses `get`,
`set`, `delete`, `flash` and `take_flashes`. A flash is shown once, on the
next page: at most 10 are kept, of at most 500 bytes each.

## the two stores

- [`SessionCookie.store`] keeps the whole session in a signed cookie and
  nothing on the server. **The cookie is signed, not encrypted**: the
  browser can read it, so never put a secret in it. A copy stays valid
  until it expires, even after logout. A session expires 14 days after
  it starts or `regenerate()` renews it, unless you pass another
  `max_age_ns` (in nanoseconds) to [`Session.middleware`]. With
  `rolling = true`, a session in use also renews once less than half of
  its lifetime remains.

  The signed token is limited to 3800 bytes by default, so the whole
  cookie line stays under the 4096 bytes a browser keeps. The token is
  base64 of the session's JSON and a signature, so the JSON gets about
  2700 bytes. A session that does not fit causes a 500. Keep ids in the
  session, not objects, and bound what a visitor can put in it.
- [`SessionSqlite.store`] keeps the data in a SQLite table under a
  random id, and the cookie holds only that id. You can revoke a
  session, and `destroy_subject` ends all sessions for one user. It runs
  queries on the serving thread. A point lookup takes microseconds, but
  if another process writes to the file, give sessions a database of
  their own.

## listing and ending sessions

A "your devices" page needs a user's sessions without their cookies.
[`SessionSqlite.list`] returns all live sessions, or one user's
sessions, most recently seen first. Each session has a public id that is
not a credential and survives regeneration. [`SessionSqlite.destroy_id`]
ends the session it names. Because the id is shown to the user, check
that the user may end the session, or pass the user as `subject` so it
ends only if it is theirs.

A user is matched by three subjects, each while the session holds that
login (`subjects` lists them):

- the name `session:bind_subject` gave the session
- the `sub` of a login with [`Web.oidc`]
- the handle, in base64url, of a login with [`Web.passkeys`]

A later login leaves the binding in place, so an app that binds a
session must bind it again if another person may have logged in. If one
person has several subjects, end the sessions of each.

`session:label("M's iPad")` gives a session a name to show beside it,
and [`SessionSqlite.label`] renames one by its id.
[`SessionSqlite.info`] returns the request's own session (from
`session:id()`) to mark it on the page, or false if it is not live.

With `seen_interval_ns`, the store records when and from which client
address each session was last used. It writes after a request that reads
or saves the session, at most once per interval. For example, a page
that polls every second writes once a minute with
`seen_interval_ns = Clock.seconds(60)`. Without `seen_interval_ns`,
nothing is recorded. An existing table without these columns gains them,
and each of its sessions gains a public id, the first time the store
opens it.

## keys come from the environment

A signed cookie needs a key, and a key never goes in source.
[`Secret.keys_from_env`] reads a comma-separated list of keys, newest
first (`new,old` while rotating a key out). It refuses any key that is
not hex, base64 or base64url of at least 32 bytes, or that has too few
distinct bytes. [`Secret.generate`] makes a key:
`cosmic -e 'print(require("cosmic.web.secret").generate())'`. There is
no default key. A published default lets anyone forge an app's sessions.

## the app

`greet.tl` takes the session options, so the same routes run over either
store. `hello` keeps the visitor's name in the session and flashes a
greeting. A visitor chooses the name, so the route limits its length
before storing it. With the signed-cookie store, an unbounded name could
push the cookie past its limit and return a 500. A form that is not
UTF-8 text returns a 400 before the route reads it, which suits a
session that holds JSON.

`login` calls `session:regenerate()`, which gives the session a new id
and drops the secret that [the CSRF layer](web-security.md) keeps in it.
A cookie planted before login is worth nothing after it. Call
`session:regenerate()` at login and on any change of privilege, and call
`session:invalidate()` at logout.

```teal file=greet.tl
--- The visits app: a greeting kept in the session, and a login.

local Input = require("cosmic.web.input")
local Session = require("cosmic.web.session")
local Url = require("cosmic.url")
local Web = require("cosmic.web")

local record Greet
end

--- The longest name taken, in bytes: a session in a signed cookie has
--- little room, and a name is typed by whoever visits.
local MAX_NAME <const> = 100

--- The app over the sessions `options` describes.
function Greet.app(options: Session.Options): Web.App
  return Web.app{
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        local session = Session.of(req)
        local lines: mut {string} = {}
        for _, note in ipairs(session:take_flashes()) do lines[#lines + 1] = note.text end
        lines[#lines + 1] = "name: " .. (session:get_string("name") or "")
        return Web.text(table.concat(lines, "\n"))
      end, { name = "home" }),

      Web.post("/hello", function(req: Web.Request): Web.Response
        local read = Input.form(req)
        local invalid = read.invalid
        if invalid ~= nil then return Web.abort(invalid.status, invalid.message) end
        local name = Url.query_last(assert(read.value), "name") or ""
        if #name > MAX_NAME then return Web.abort(422, "the name is longer than 100 bytes") end
        local session = Session.of(req)
        session:set("name", name)
        session:flash("success", "hello, " .. name)
        return Web.redirect((assert(req:url_for("home"))))
      end, { name = "hello" }),

      Web.post("/login", function(req: Web.Request): Web.Response
        local session = Session.of(req)
        session:regenerate()
        session:set("user", "ada")
        session:bind_subject("ada")
        return Web.text("in")
      end),

      Web.post("/logout", function(req: Web.Request): Web.Response
        Session.of(req):invalidate()
        return Web.text("out")
      end),

      Web.get("/me", function(req: Web.Request): Web.Response
        return Web.text(Session.of(req):get_string("user") or "anonymous")
      end),
    },
    middleware = { Session.middleware(options) },
  }
end

return Greet
```

The program picks the store from the environment: `VISITS_DB` names a
SQLite file, and without it the sessions live in a signed cookie.

```teal file=app.tl
--- The program: serves the visits app on the loopback.

local Greet = require("greet")
local Env = require("cosmic.env")
local Log = require("cosmic.log")
local Net = require("cosmic.net")
local Secret = require("cosmic.web.secret")
local Session = require("cosmic.web.session")
local SessionCookie = require("cosmic.web.session.cookie")
local SessionSqlite = require("cosmic.web.session.sqlite")
local Sqlite = require("cosmic.sqlite")
local Web = require("cosmic.web")

local log = Log.new("visits")

--- The session store the environment asks for.
local function store(): (Session.Store?, string)
  local path = Env.get("VISITS_DB")
  if path ~= nil then
    local db, why = Sqlite.open(path, { writable = true })
    if db == nil then return nil, tostring(why) end
    local made, made_why = SessionSqlite.store(db)
    if made == nil then return nil, tostring(made_why) end
    return made, ""
  end
  local keys, trouble = Secret.keys_from_env("VISITS_KEYS")
  if keys == nil then return nil, tostring(trouble) end
  return SessionCookie.store{ keys = keys }, ""
end

return function(): integer
  local sessions, why = store()
  if sessions == nil then
    log:complain(why)
    return 2
  end
  local ok, trouble = Web.serve(Greet.app{ store = sessions }, { server = { listeners = { Net.tcp("127.0.0.1", 8080) } } })
  if not ok then
    log:complain(tostring(trouble))
    return 1
  end
  return 0
end
```

## testing the stores

The tests build the app over each store and check that:

- a weak key is refused
- a greeting is flashed once
- a name that is too long is refused
- a signed session sets the expected cookie
- a stored session can be revoked for every device of a user
- login changes the session's id

The cookie is `Secure` and named `__Host-session` (`__Secure-session`
with a `domain`). A browser requires a `__Host-` cookie to have
`Secure`, path `/` and no domain, so neither an http page nor a sibling
subdomain can replace it. This holds regardless of the request's scheme,
because behind a proxy that ends TLS the app sees http. A browser sends
the cookie back only over https, so the test client uses an https page
(`scheme = "https"`). An app in development mode ([`Dev.app`]) follows
the request's scheme and works over plain http on the loopback. An app
served over plain http anywhere else passes `secure = false`, and its
cookie is a plain `session`.

```teal file=greet_test.tl
local Greet = require("greet")
local Secret = require("cosmic.web.secret")
local SessionCookie = require("cosmic.web.session.cookie")
local Clock = require("cosmic.clock")
local SessionSqlite = require("cosmic.web.session.sqlite")
local Sqlite = require("cosmic.sqlite")
local Web = require("cosmic.web")

--- A browser on an https page of the app.
local function browser(app: Web.App): Web.TestClient
  local client = Web.test_client(app)
  client.scheme = "https"
  return client
end

local function signed(): Web.TestClient
  return browser(Greet.app{ store = SessionCookie.store{ keys = { Secret.generate() } } })
end

local function test_a_weak_key_is_refused()
  local ok, why = Secret.check("changeme")
  assert(not ok and tostring(why):find("at least 32 bytes", 1, true) ~= nil)
  assert(#assert(Secret.parse_keys(Secret.generate() .. "," .. Secret.generate())) == 2)
end

local function test_a_greeting_is_flashed_once()
  local client = signed()
  local sent = client:post("/hello", { form = { name = "Ada" }, follow_redirects = true })
  assert(sent.body:find("hello, Ada", 1, true) and sent.body:find("name: Ada", 1, true))
  local again = client:get("/").body
  assert(again:find("hello, Ada", 1, true) == nil and again:find("name: Ada", 1, true) ~= nil, "a flash is shown once")
end

local function test_a_name_that_would_not_fit_is_refused_not_a_500()
  local client = signed()
  assert(client:post("/hello", { form = { name = ("x"):rep(101) } }).status == 422)
  assert(client:post("/hello", { form = { name = "\255\254" } }).status == 400, "text only")
  assert(client:post("/hello", { form = { name = ("x"):rep(100) } }).status == 303)
end

local function test_a_signed_cookie_is_not_readable_to_script()
  local cookie = signed():post("/login").headers["set-cookie"] or ""
  assert(cookie:find("HttpOnly", 1, true) ~= nil and cookie:find("SameSite=Lax", 1, true) ~= nil)
end

local function test_the_cookie_is_secure_and_host_prefixed()
  local cookie = signed():post("/login").headers["set-cookie"] or ""
  assert(cookie:find("^__Host%-session=") ~= nil, cookie)
  assert(cookie:find("Secure", 1, true) ~= nil and cookie:find("Path=/", 1, true) ~= nil)
  local store = SessionCookie.store{ keys = { Secret.generate() } }
  local plain = Web.test_client(Greet.app{ store = store, secure = false }):post("/login").headers["set-cookie"] or ""
  assert(plain:find("^session=") ~= nil and plain:find("Secure", 1, true) == nil, plain)
end

local function test_a_stored_session_can_be_revoked()
  local store = assert(SessionSqlite.store((assert(Sqlite.memory()))))
  local laptop = browser(Greet.app{ store = store })
  laptop:post("/login")
  assert(laptop:get("/me"):text() == "ada")
  assert(assert(SessionSqlite.destroy_subject(store, "ada")) == 1)
  assert(laptop:get("/me"):text() == "anonymous")
end

local function test_login_gives_the_session_a_new_id_and_logout_ends_it()
  local store = assert(SessionSqlite.store((assert(Sqlite.memory()))))
  local client = browser(Greet.app{ store = store })
  local before = client:post("/hello", { form = { name = "Ada" } }).headers["set-cookie"]
  local after = client:post("/login").headers["set-cookie"]
  assert(before ~= nil and after ~= nil and before:match("^[^;]+") ~= after:match("^[^;]+"))
  client:post("/logout")
  assert(client:get("/me"):text() == "anonymous")
end

local function test_a_user_lists_their_sessions_and_ends_one_by_its_id()
  local store = assert(SessionSqlite.store((assert(Sqlite.memory())), { seen_interval_ns = Clock.seconds(60) }))
  local laptop = browser(Greet.app{ store = store })
  local phone = browser(Greet.app{ store = store })
  laptop:post("/login")
  phone:post("/login")
  local now = Clock.now_ns() // 1000000000
  local mine = assert(SessionSqlite.list(store, now, { subject = "ada" }))
  local first = assert(mine[1])
  assert(#mine == 2 and first.seen_at ~= nil, "a login saves the session, so it is seen")
  assert(assert(SessionSqlite.destroy_id(store, first.id, "grace")) == 0, "not grace's to end")
  assert(assert(SessionSqlite.destroy_id(store, first.id, "ada")) == 1)
  local left = { laptop:get("/me"):text(), phone:get("/me"):text() }
  table.sort(left)
  assert(left[1] == "ada" and left[2] == "anonymous")
end
```

`cosmic test` builds the project and runs the file. `--quiet` leaves out the
figures of a run that passes.

```sh
cosmic test --quiet
```

```output
test: 8 tests passed
```

[`cosmic.web`]: ../../cosmic/web/init.tl
[`Dev.app`]: ../../cosmic/web/dev.tl
[`Secret.generate`]: ../../cosmic/web/secret.tl
[`Secret.keys_from_env`]: ../../cosmic/web/secret.tl
[`Session.middleware`]: ../../cosmic/web/session/init.tl
[`Session.of`]: ../../cosmic/web/session/init.tl
[`SessionCookie.store`]: ../../cosmic/web/session/cookie.tl
[`SessionSqlite.destroy_id`]: ../../cosmic/web/session/sqlite.tl
[`SessionSqlite.info`]: ../../cosmic/web/session/sqlite.tl
[`SessionSqlite.label`]: ../../cosmic/web/session/sqlite.tl
[`SessionSqlite.list`]: ../../cosmic/web/session/sqlite.tl
[`SessionSqlite.store`]: ../../cosmic/web/session/sqlite.tl
[`Web.oidc`]: ../../cosmic/web/init.tl
[`Web.passkeys`]: ../../cosmic/web/init.tl
