--- Passkeys for a cosmic.web app. Users register a passkey and log in with it through JSON endpoints handled by this
--- middleware and a page script it serves. [`cosmic.webauthn`] performs the checks; the session and a store hold the
--- state.
---
---     local Session = require("cosmic.web.session")
---     local SessionSqlite = require("cosmic.web.session.sqlite")
---     local Web = require("cosmic.web")
---
---     local app = Web.app{
---       routes = routes,
---       middleware = {
---         Session.middleware{ store = assert(SessionSqlite.store(db)) },
---         Web.passkeys{
---           rp_id = "example.com", rp_name = "Example", origin = "https://example.com",
---           store = assert(Web.passkey_store(db)),
---           user = function(req: Web.Request): Web.PasskeyUser?
---             -- Who may add a passkey now: the account logged in, or
---             -- one this browser is making. Never one named by the
---             -- request alone: a registration logs in as its user.
---             return account_of(req)
---           end,
---         },
---       },
---     }
---
--- A page loads `/auth/passkey/script.js` and calls `cosmicPasskeys.register()` to add a passkey for the user that
--- `user` names, or `cosmicPasskeys.login()` to log in with one. Each returns a promise. `cosmicPasskeys.logout()`
--- ends the session. `login({ conditional: true })` offers passkeys in the browser's autofill for an input with
--- `autocomplete="username webauthn"`. `login({ next: "/admin" })` redirects there after login (the page's path by
--- default; `go: false` stays on the page). The script requires a browser with
--- `PublicKeyCredential.parseCreationOptionsFromJSON`.
---
--- Under the prefix (`/auth/passkey`), the middleware handles:
---
--- - `POST /register/begin` and `POST /login/begin`: returns options for `navigator.credentials.create` or `.get`
---   with a new challenge kept in the session for five minutes (up to four of each at once, one per tab).
--- - `POST /register/finish`: checks the new passkey against that challenge, stores it, and logs in with it.
--- - `POST /login/finish`: looks up the passkey in the store, checks the proof, saves its new counter, and logs in
---   with a regenerated session.
--- - `POST /logout`: ends the session and redirects the browser to `after_logout`.
--- - `GET /script.js`: serves the page script.
---
--- Every POST except logout must be JSON (`Content-Type: application/json`), which another site's page cannot send
--- without the browser asking this app first. Any such POST whose `Origin` is not `origin` is refused. A browser
--- sends `Origin` with each such POST; a request with no `Origin` is accepted as a request from a program. Each
--- challenge is used once: the store records it ([`Store.spend`]) because a session in a signed cookie cannot forget
--- it, and later responses to that challenge are refused.
---
--- Login does not name a user first. The browser offers the passkeys it holds for `rp_id`, and the chosen passkey's
--- user handle identifies who logs in. [`Web.who`] returns that identity for every later request in the session while
--- the store keeps the passkey. Removing a passkey ([`Store.remove`]) logs out every session it logged in on its next
--- request, though the session and its other data stay. A passkey login replaces a [`Web.oidc`] login; a
--- registration, whose user the app named, leaves the [`Web.oidc`] login in place. While the session holds the login,
--- [`cosmic.web.session.sqlite`] finds it by the user handle in base64url ([`SessionSqlite.destroy_subject`]), and by
--- the provider's `sub` too when that login was left.
---
--- [`Web.require_login`] accepts a passkey login. Without [`Web.oidc`] beside it, a page that requires login gets 401
--- instead of a redirect, because login runs from a script on the app's own page.
---
--- [`cosmic.web.session`]'s middleware must run outside this one. Under its signed cookie store
--- ([`cosmic.web.session.cookie`]), logout ends the session only in the browser: a copy of the cookie stays logged in
--- until it expires.
--- @public

local Codec = require("cosmic.codec")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Json = require("cosmic.json")
local Identities = require("cosmic.web.identity")
local Login = require("cosmic.web.login")
local Response = require("cosmic.web.response")
local Session = require("cosmic.web.session")
local Sqlite = require("cosmic.sqlite")
local Types = require("cosmic.web.types")
local Webauthn = require("cosmic.webauthn")

local record Passkeys
  --- Who a passkey is registered for, as [`Passkeys.Options.user`]
  --- names them.
  record User
    --- The user handle: 1 to 64 opaque bytes the app chooses for the account, never an email address or a name. A
    --- passkey stores it, and login returns it. Generate it at random when you create the account (16 bytes of
    --- [`Rand.entropy`]), store it with the account, and look it up there. If you derive the handle from user input,
    --- anyone can type the same input and register a passkey that logs in to the account. A handle equal to `name` or
    --- `display_name` raises.
    handle: string
    --- The name the user knows the account by, which the browser shows.
    name: string
    --- A name to show; `name` by default.
    display_name?: string
  end

  --- Who logged in with a passkey: see [`cosmic.web.identity.Passkey`].
  type Identity = Identities.Passkey

  --- Where passkeys are kept: [`Web.passkey_store`] makes one in SQLite.
  --- Each of its functions returns nil and a [`Failure`] when the store
  --- itself fails, which is a 500.
  record Store
    --- Returns the passkey for credential id `id`, or false if none is stored.
    find: function(Store, id: string): (Webauthn.Credential | false) | (nil, Failure)
    --- Returns the passkeys for `user_handle`.
    list: function(Store, user_handle: string): ({Webauthn.Credential}) | (nil, Failure)
    --- Stores a new passkey. Returns true, or false if a passkey with the same id is already stored for any user.
    add: function(Store, credential: Webauthn.Credential): (boolean) | (nil, Failure)
    --- Updates a passkey's `sign_count` and `backed_up` after a login. Returns false if the passkey is not in the
    --- store.
    update: function(Store, credential: Webauthn.Credential): (boolean) | (nil, Failure)
    --- Removes the passkey for credential id `id`, returning true if one was stored. Any session logged in with that
    --- passkey is logged out.
    remove: function(Store, id: string): (boolean) | (nil, Failure)
    --- Marks `challenge` as used until `lapses` (seconds since the epoch) and drops entries expiring at or before
    --- `now`. Returns true the first time, or false if `challenge` is already marked.
    spend: function(Store, challenge: string, lapses: integer, now: integer): (boolean) | (nil, Failure)
  end

  --- What [`Web.passkey_store`] takes; every field is optional.
  record StoreOptions
    --- The table's name, a plain identifier ("web_passkeys").
    table?: string
  end

  --- What [`Web.passkeys`] takes.
  record Options
    --- The relying party id: the app's registrable domain or a host
    --- under it, which each passkey is bound to. The host of `origin`
    --- must be it or under it.
    rp_id: string
    --- The name to show for the app.
    rp_name: string
    --- The origin serving the app's pages, such as `https://example.com`. Must be https, or http to this machine as a
    --- browser counts it (a loopback address or `localhost`), for tests.
    origin: string
    --- Where the passkeys are kept.
    store: Store
    --- Returns the user allowed to register a passkey for `req`, or nil to refuse with 401. Return the logged-in
    --- account or a sign-up held in the session. Registration logs in as the returned user, so do not take the user
    --- from a header or form field alone, or anyone can claim any account. During sign-up, reserve the name first and
    --- reject names already taken; otherwise a second browser signing up under the same name adds its passkey to the
    --- first account.
    user: function(req: Types.Request): User?
    --- The paths' prefix ("/auth/passkey").
    prefix?: string
    --- Where logout sends the browser after ("/").
    after_logout?: string
    --- Whether the authenticator must verify the user (for example, with a PIN or fingerprint) in addition to user
    --- presence. Defaults to false: verification is requested ("preferred"), but a passkey that does not verify is
    --- accepted.
    require_verification?: boolean
    --- How long a login stays valid, in nanoseconds (at least one second), or nil to match the session lifetime.
    --- Truncated to whole seconds.
    max_age_ns?: integer
    --- The time in seconds since the epoch, for a test.
    now?: function(): integer
  end
end

--- What is under way for a challenge, taken from the session.
local record Taken
  --- The challenge, raw bytes.
  challenge: string
  --- What the session kept with it.
  entry: {string: Json.Value}
  --- When it lapses, in seconds since the epoch.
  lapses: integer
  --- The time the challenge was taken, before `lapses`. Passed as `now` to [`Store.spend`] so it never drops the
  --- challenge it just recorded, even if the checks in between were slow.
  taken_at: integer
end

--- The key a request's identity is kept under.
local IDENTITY: Types.Key<Passkeys.Identity> = Identities.PASSKEY

--- The session key of who logged in.
local KEPT <const> = Login.PASSKEY
--- How long a registration or login under way may take, in seconds: the
--- options' `timeout`, and a little.
local PENDING_SECONDS <const> = 330
--- Pending registrations and logins, keyed by challenge and kept separate so a page waiting on login autofill can
--- still register.
local REGISTERING: Login.Pending = Login.pending("_passkey_register", PENDING_SECONDS)
local LOGGING_IN: Login.Pending = Login.pending("_passkey_login", PENDING_SECONDS)

--- The page's script, with the prefix in place of `PREFIX`.
local SCRIPT <const> = [[
(() => {
  "use strict";
  const prefix = PREFIX;
  async function post(path, body) {
    const res = await fetch(prefix + path, {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body ?? {}),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.detail || `passkey: ${res.status}`);
    return data;
  }
  async function register() {
    const options = await post("/register/begin");
    const credential = await navigator.credentials.create({
      publicKey: PublicKeyCredential.parseCreationOptionsFromJSON(options),
    });
    return post("/register/finish", credential.toJSON());
  }
  async function login(opts = {}) {
    const options = await post("/login/begin");
    const request = { publicKey: PublicKeyCredential.parseRequestOptionsFromJSON(options) };
    if (opts.conditional) request.mediation = "conditional";
    if (opts.signal) request.signal = opts.signal;
    const credential = await navigator.credentials.get(request);
    const next = opts.next ?? location.pathname + location.search;
    const done = await post(`/login/finish?next=${encodeURIComponent(next)}`, credential.toJSON());
    if (opts.go !== false) location.assign(done.next);
    return done;
  }
  async function logout() {
    const res = await fetch(prefix + "/logout", { method: "POST", credentials: "same-origin" });
    location.assign(res.url);
  }
  window.cosmicPasskeys = { register, login, logout };
})();
]]

--- The member `name` of `object`, base64url, decoded.
local function decoded(object: {string: Json.Value}, name: string): string?
  local value = Json.string_of(object[name])
  if value == nil then return nil end
  local bytes, _ = Codec.unbase64url(value)
  return bytes
end

--- The host of `url` where it is an origin, https or http to this
--- machine as a browser counts it ([`Login.secure`]).
local function origin_host(url: string): string?
  local parts = Login.secure(url, true)
  if parts == nil or parts.path ~= "" or parts.query ~= nil or parts.userinfo ~= nil or parts.fragment ~= nil then
    return nil
  end
  return parts.host
end

--- Returns the base64url challenge from `answer`'s `clientDataJSON`, or nil if missing. Used only to look up the
--- pending flow; [`Webauthn`] verifies it.
local function answer_challenge(answer: {string: Json.Value}): string?
  local response, _ = Json.to_object(answer["response"])
  if response == nil then return nil end
  local data = decoded(response, "clientDataJSON")
  if data == nil then return nil end
  local client, _ = Json.decode_object(data)
  if client == nil then return nil end
  return Json.string_of(client["challenge"])
end

--- The identity the session's `kept` value holds, or nil.
local function kept_identity(value: Json.Value?): Passkeys.Identity?
  if value == nil then return nil end
  local object, _ = Json.to_object(value)
  if object == nil then return nil end
  local handle, id = decoded(object, "user"), decoded(object, "credential")
  local at, verified = object["at"], object["verified"]
  if handle == nil or id == nil or not at is integer or not verified is boolean then return nil end
  return { user_handle = handle, credential_id = id, user_verified = verified, logged_in_at = at }
end

--- Returns the passkey registration and login middleware. Raises if `origin` is not lowercase https (or http to this
--- machine), if `origin`'s host is not `rp_id` or under it, or if `prefix` or `after_logout` is not a path of this
--- app.
function Passkeys.middleware(opts: Passkeys.Options): Types.Middleware
  local host = origin_host(opts.origin)
  if host == nil or opts.origin ~= opts.origin:lower() then
    error("passkeys: origin must be an https origin, lowercase, with no path", 2)
  end
  local rp_id = opts.rp_id
  if rp_id == "" or (host ~= rp_id and host:sub(-#rp_id - 1) ~= "." .. rp_id) then
    error("passkeys: the host of origin must be rp_id or under it", 2)
  end
  local prefix = Login.path(opts.prefix, "/auth/passkey", "passkeys: prefix")
  if prefix:sub(-1) == "/" then error("passkeys: prefix must have no trailing /", 2) end
  local after_logout = opts.after_logout or "/"
  if not Response.local_path(after_logout) then
    error("passkeys: after_logout must be a path of this app", 2)
  end
  local store = opts.store
  local max_age_ns = opts.max_age_ns
  if max_age_ns ~= nil and (math.type(max_age_ns) ~= "integer" or max_age_ns < Clock.seconds(1)) then
    error("passkeys: max_age_ns is a number of nanoseconds, at least a second", 2)
  end
  local max_age = if max_age_ns ~= nil then max_age_ns // Clock.seconds(1) else nil end
  local verification: Webauthn.UserVerification = if opts.require_verification == true then "required" else "preferred" end
  local now = Login.clock(opts.now)
  local script = SCRIPT:gsub("PREFIX", function(): string return (assert(Json.encode(prefix))) end)

  local function failed(req: Types.Request, why: Failure): Types.Response
    local sink = req.app.spec.sink
    if sink ~= nil then sink:line(tostring(why)) end
    return Response.problem(500, "the passkeys cannot be read")
  end

  --- Starts a new challenge in `pending` with `entry` and returns the challenge.
  local function begin(session: Session.Handle, pending: Login.Pending, entry: mut {string: Json.Value}): string
    local challenge = Webauthn.challenge()
    pending:begin(session, Codec.base64url(challenge), entry, now())
    return challenge
  end

  --- Takes from the session the entry under way at `pending` for the challenge `answer` names. Returns the entry and
  --- the challenge, or nil if none exists. The entry lapses when its spent row in the store does. It can be taken
  --- only before then, never once the store may have forgotten it.
  local function taken(session: Session.Handle, pending: Login.Pending, answer: {string: Json.Value}): Taken?
    local named = answer_challenge(answer)
    if named == nil then return nil end
    local t = now()
    local entry = pending:find(session, named, t)
    if entry == nil then return nil end
    pending:spend(session, named, t)
    local challenge, _ = Codec.unbase64url(named)
    local at = entry["at"]
    if challenge == nil or not at is integer then return nil end
    return { challenge = challenge, entry = entry, lapses = at + pending.seconds, taken_at = t }
  end

  --- Marks `took`'s challenge as used in the store. Returns nil on success, or a response refusing the request.
  local function spent(req: Types.Request, took: Taken): Types.Response?
    local fresh, why = store:spend(took.challenge, took.lapses, took.taken_at)
    if fresh == nil then return failed(req, why) end
    if not fresh then
      return Response.problem(400, "this challenge is answered already")
    end
    -- If the challenge lapsed during the store call, another request's spend may have dropped it, letting this spend
    -- succeed.
    if now() >= took.lapses then return Response.problem(400, "this challenge has lapsed") end
    return nil
  end

  local function expected(challenge: string): Webauthn.Expected
    return {
      challenge = challenge, origin = opts.origin, rp_id = rp_id,
      user_verification = opts.require_verification,
    }
  end

  --- Logs in with `credential` in a regenerated session. Any [`Web.oidc`] login stays; a caller whose user may differ
  --- must clear it.
  local function log_in(session: Session.Handle, credential: Webauthn.Credential, verified: boolean)
    session:regenerate()
    session:set(KEPT, {
      user = Codec.base64url(credential.user_handle), credential = Codec.base64url(credential.id), verified = verified, at = now(),
    })
  end

  local function register_begin(req: Types.Request): Types.Response
    local user = opts.user(req)
    if user == nil then return Response.problem(401, "log in to add a passkey") end
    if #user.handle == 0 or #user.handle > 64 then
      error("passkeys: the user function returned a handle that is not 1 to 64 bytes")
    end
    if user.handle == user.name or user.handle == user.display_name then
      error("passkeys: the user function returned the account's name as its handle")
    end
    local kept, why = store:list(user.handle)
    if kept == nil then return failed(req, why) end
    local challenge = begin(Session.of(req), REGISTERING, { user = Codec.base64url(user.handle) })
    return Response.json(Webauthn.creation_options({
      rp_id = rp_id, rp_name = opts.rp_name, user_id = user.handle, user_name = user.name,
      display_name = user.display_name, exclude = kept, user_verification = verification,
    }, challenge))
  end

  local function register_finish(req: Types.Request, answer: {string: Json.Value}): Types.Response
    local session = Session.of(req)
    local took = taken(session, REGISTERING, answer)
    if took == nil then
      return Response.problem(400, "no registration of this browser is under way for this answer")
    end
    local user = opts.user(req)
    local handle = decoded(took.entry, "user")
    if user == nil or user.handle ~= handle then
      return Response.problem(401, "the registration is not for the user logged in")
    end
    local credential, why = Webauthn.verify_registration(answer, user.handle, expected(took.challenge))
    if credential == nil then return Response.problem(400, tostring(why)) end
    local refused = spent(req, took)
    if refused ~= nil then return refused end
    local added, wrong = store:add(credential)
    if added == nil then return failed(req, wrong) end
    if not added then
      return Response.problem(409, "this passkey is registered already")
    end
    log_in(session, credential, credential.user_verified)
    return Response.json({ id = Codec.base64url(credential.id) }, { status = 201 })
  end

  local function login_begin(req: Types.Request): Types.Response
    local none: mut {string: Json.Value} = {}
    local challenge = begin(Session.of(req), LOGGING_IN, none)
    return Response.json(Webauthn.request_options({ rp_id = rp_id, user_verification = verification }, challenge))
  end

  local function login_finish(req: Types.Request, answer: {string: Json.Value}): Types.Response
    local session = Session.of(req)
    local took = taken(session, LOGGING_IN, answer)
    if took == nil then
      return Response.problem(400, "no login of this browser is under way for this answer")
    end
    local id, bad = Webauthn.credential_id(answer)
    if id == nil then return Response.problem(400, tostring(bad)) end
    local credential, why = store:find(id)
    if credential == nil then return failed(req, why) end
    if credential == false then
      return Response.problem(401, "this passkey is not registered here")
    end
    local assertion, refused = Webauthn.verify_authentication(answer, credential, expected(took.challenge))
    if assertion == nil then return Response.problem(401, tostring(refused)) end
    local used = spent(req, took)
    if used ~= nil then return used end
    credential.sign_count = assertion.sign_count
    credential.backed_up = assertion.backed_up
    local updated, wrong = store:update(credential)
    if updated == nil then return failed(req, wrong) end
    if not updated then
      return Response.problem(401, "this passkey is not registered here")
    end
    Login.forget(session)
    log_in(session, credential, assertion.user_verified)
    local next_path = Login.next_of(req)
    return Response.json({ next = next_path })
  end

  --- Returns the response to a POST to one of the endpoints, `step`.
  local function answer(req: Types.Request, step: string): Types.Response
    if req.method ~= "POST" then
      local res = Response.problem(405, "this takes a POST")
      Response.add_header(res, "Allow", "POST")
      return res
    end
    local from = req:header("origin")
    if from ~= nil and from ~= opts.origin then
      return Response.problem(403, "only the app's own pages can call this")
    end
    if step == "/logout" then
      Session.of(req):invalidate()
      return Response.redirect(after_logout, { status = 303 })
    end
    if Fields.media_type(req:header("content-type")).essence ~= "application/json" then
      return Response.problem(415, "this takes JSON")
    end
    if step == "/register/begin" then return register_begin(req) end
    if step == "/login/begin" then return login_begin(req) end
    local body, unread = req:text()
    if body == nil then return Response.problem(400, tostring(unread)) end
    local object, wrong = Json.decode_object(body)
    if object == nil then
      return Response.problem(400, "the answer is not a JSON object: " .. tostring(wrong))
    end
    if step == "/register/finish" then return register_finish(req, object) end
    return login_finish(req, object)
  end

  local steps: {string: boolean} = {
    ["/register/begin"] = true, ["/register/finish"] = true, ["/login/begin"] = true,
    ["/login/finish"] = true, ["/logout"] = true,
  }

  --- Sets the request's identity from its session. Returns nil, or a 500 response if the store fails.
  local function identify(req: Types.Request): Types.Response?
    local session = req:get(Session.KEY)
    if session == nil then return nil end
    local identity = kept_identity(session:get(KEPT))
    if identity == nil or (max_age ~= nil and now() - identity.logged_in_at >= max_age) then
      return nil
    end
    -- Removing a passkey from the store logs out all its sessions, including copies of a signed cookie.
    local credential, why = store:find(identity.credential_id)
    if credential == nil then return failed(req, why) end
    if credential ~= false and credential.user_handle == identity.user_handle then
      req:set(IDENTITY, identity)
    end
    return nil
  end

  return function(inner: Types.Handler): Types.Handler
    return function(req: Types.Request): Types.Response
      local outcome = req.outcome
      local routed = outcome == nil or (outcome.kind ~= "bad_host" and outcome.kind ~= "bad_path" and
        outcome.kind ~= "redirect")
      local path = req.path
      local step: string? = nil
      if routed and path:sub(1, #prefix + 1) == prefix .. "/" then step = path:sub(#prefix + 1) end
      -- Neither queries the store, so logout still works when the store fails.
      if step == "/logout" then return answer(req, "/logout") end
      if step == "/script.js" and (req.method == "GET" or req.method == "HEAD") then
        return Response.text(script, { headers = {
          ["Content-Type"] = "text/javascript; charset=utf-8", ["Cache-Control"] = "no-cache",
        } })
      end
      local refused = identify(req)
      if refused ~= nil then return refused end
      if step ~= nil and steps[step] == true then return answer(req, step) end
      return inner(req)
    end
  end
end

--- The columns a passkey is kept in, in the order a row is read.
local COLUMNS <const> = "id, user_handle, public_key, alg, sign_count, backup_eligible, backed_up, " ..
  "transports, user_verified, aaguid"

local function credential_of(r: Sqlite.Row): Webauthn.Credential
  local transports, _ = Json.decode(r:text(8))
  local list, _ = Json.to_array(transports)
  local names: mut {string} = {}
  for _, name in ipairs(list or {}) do
    if name is string then names[#names + 1] = name end
  end
  return {
    id = r:blob(1), user_handle = r:blob(2), public_key = r:blob(3), alg = r:integer(4),
    sign_count = r:integer(5), backup_eligible = r:integer(6) ~= 0, backed_up = r:integer(7) ~= 0,
    transports = names, user_verified = r:integer(9) ~= 0, aaguid = r:blob(10),
  }
end

local function flag(b: boolean): Sqlite.Value
  return { integer = if b then 1 else 0 end }
end

--- Returns a [`Passkeys.Store`] backed by the SQLite database `db`, creating its tables if missing. One table stores
--- passkeys keyed by credential id with an index on user handle; a second table (`<table>_spent`) tracks used
--- challenges until they lapse. Returns nil and a [`Failure`] if table creation fails. Like
--- [`cosmic.web.session.sqlite`], queries block the server's thread, but each touches only one row or one user.
function Passkeys.sqlite_store(db: Sqlite.Handle, opts?: Passkeys.StoreOptions): (Passkeys.Store) | (nil, Failure)
  local name = (opts and opts.table) or "web_passkeys"
  if not name:match("^[%a_][%w_]*$") then
    error("passkeys: the table's name must be a plain identifier", 2)
  end
  local made, why = db:exec(([[
    CREATE TABLE IF NOT EXISTS %s (
      id BLOB PRIMARY KEY, user_handle BLOB NOT NULL, public_key BLOB NOT NULL, alg INTEGER NOT NULL,
      sign_count INTEGER NOT NULL, backup_eligible INTEGER NOT NULL, backed_up INTEGER NOT NULL,
      transports TEXT NOT NULL, user_verified INTEGER NOT NULL, aaguid BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS %s_user ON %s (user_handle);
    CREATE TABLE IF NOT EXISTS %s_spent (challenge BLOB PRIMARY KEY, lapses INTEGER NOT NULL);
    CREATE INDEX IF NOT EXISTS %s_spent_lapses ON %s_spent (lapses);
  ]]):format(name, name, name, name, name, name))
  if not made then return nil, Failure.within(why, "passkeys") end
  local store: Passkeys.Store = {
    find = function(_: Passkeys.Store, id: string): (Webauthn.Credential | false) | (nil, Failure)
      local found, wrong = db:map(("SELECT %s FROM %s WHERE id = ?1"):format(COLUMNS, name),
        { { blob = id } }, credential_of)
      if found == nil then return nil, Failure.within(wrong, "passkeys") end
      local credential = found[1]
      if credential == nil then return false end
      return credential
    end,
    list = function(_: Passkeys.Store, user_handle: string): ({Webauthn.Credential}) | (nil, Failure)
      local found, wrong = db:map(("SELECT %s FROM %s WHERE user_handle = ?1 ORDER BY rowid"):format(
        COLUMNS, name), { { blob = user_handle } }, credential_of)
      if found == nil then return nil, Failure.within(wrong, "passkeys") end
      return found
    end,
    add = function(_: Passkeys.Store, c: Webauthn.Credential): (boolean) | (nil, Failure)
      local ok, wrong = db:run(("INSERT INTO %s (%s) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10) " ..
        "ON CONFLICT (id) DO NOTHING"):format(name, COLUMNS), {
          { blob = c.id }, { blob = c.user_handle }, { blob = c.public_key }, { integer = c.alg },
          { integer = c.sign_count }, flag(c.backup_eligible), flag(c.backed_up),
          { text = assert(Json.encode(Json.array(c.transports))) }, flag(c.user_verified), { blob = c.aaguid },
        })
      if not ok then return nil, Failure.within(wrong, "passkeys") end
      return db:changes() == 1
    end,
    update = function(_: Passkeys.Store, c: Webauthn.Credential): (boolean) | (nil, Failure)
      local ok, wrong = db:run(("UPDATE %s SET sign_count = ?2, backed_up = ?3 WHERE id = ?1"):format(name),
        { { blob = c.id }, { integer = c.sign_count }, flag(c.backed_up) })
      if not ok then return nil, Failure.within(wrong, "passkeys") end
      return db:changes() == 1
    end,
    spend = function(_: Passkeys.Store, challenge: string, lapses: integer, now: integer): (boolean) | (nil, Failure)
      local swept, unswept = db:run(("DELETE FROM %s_spent WHERE lapses <= ?1"):format(name), { { integer = now } })
      if not swept then return nil, Failure.within(unswept, "passkeys") end
      local ok, wrong = db:run(("INSERT INTO %s_spent (challenge, lapses) VALUES (?1, ?2) " ..
        "ON CONFLICT (challenge) DO NOTHING"):format(name), { { blob = challenge }, { integer = lapses } })
      if not ok then return nil, Failure.within(wrong, "passkeys") end
      return db:changes() == 1
    end,
    remove = function(_: Passkeys.Store, id: string): (boolean) | (nil, Failure)
      local ok, wrong = db:run(("DELETE FROM %s WHERE id = ?1"):format(name), { { blob = id } })
      if not ok then return nil, Failure.within(wrong, "passkeys") end
      return db:changes() == 1
    end,
  }
  return store
end

return Passkeys
