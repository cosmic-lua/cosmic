# deploying a web app

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

A [`cosmic.web`] app ships as one program. `cosmic build` makes an
executable with `static/` and htmx inside it, and the program reads its
configuration from the environment. This guide builds `hello`, a tiny
app with a stylesheet and the configuration a deployment needs:

- where it listens
- the keys
- where the proxy in front is
- which hosts it responds to
- whether the site is https for good

This guide starts from an empty directory and needs only what [web
apps](web.md) says about routes and the app. See [the
sessions](web-sessions.md) and [security](web-security.md) guides for
the settings it uses.

## building

`cosmic build` writes the program for `cmd/hello/main.tl` (named for its
directory) into the build directory. The executable includes every file
under `static/` and the htmx files. It also includes the files under
`cmd/hello/static/`, which only `hello` carries; each replaces a file at
the same path under `static/`. `cosmic build --host` makes a native
executable for the machine it runs on, which needs no shell. The program
reads nothing from the source tree at run time, so you can copy the
executable alone to the server.

```teal file=cmd/hello/main.tl
local app = require("app")

return function(): integer
  return app()
end
```

## static files and fingerprints

A file under `static/` is a public asset. [`StaticFiles.mount`] serves
the directory under a prefix and names itself `static`.
`app:url_for("static", { path = "app.css" })` returns the fingerprinted
name, which puts ten hex digits of the content hash into the path, as in
`/static/app.<10 hex>.css`. Because a changed file gets a new URL,
caches can keep a fingerprinted file for a year (`immutable`). A page
links the fingerprinted name, and the plain name still works with
revalidation. A stale fingerprint returns 404, never a different file's
bytes.

[`StaticFiles.mount`] serves each file with a strong ETag from its
content hash, and supports `If-None-Match`, `Range`, and stored zstd and
gzip variants. A request for a hidden file or a path that climbs out of
the root returns 404.

Responses the app generates at run time (a page, a JSON body) have no
stored variant. Passing
`Web.serve(app, { server = { compress = true, ... } })` makes the server
compress text replies for the client's `Accept-Encoding`. See
[`Server.ServeSpec.compress`] for details and its warning on secrets
beside reflected input.

```teal file=static/app.css
body { font-family: system-ui, sans-serif; max-width: 32rem; margin: 2rem auto; }
```

A test of the app gives it [`Assets.memory`] in place of the executable's
files. A test of a project with a `cmd/` main is not a built program, so
it has no embedded files. [`Assets.directory`] reads a directory and
[`Assets.embedded`] the executable's own.

## the settings

The program takes its settings from the environment, in a module of its own
so that a test can give it any environment it likes:

| variable | meaning |
| --- | --- |
| `HELLO_KEYS` | signing keys for the session cookie, newest first (required) |
| `HELLO_LISTEN` | `host:port` to listen on; default `127.0.0.1:8080` |
| `HELLO_PROXIES` | where the proxy that ends TLS connects from, comma-separated: `loopback` for one on the same machine, or its addresses and prefixes (`10.0.0.0/8`) |
| `HELLO_HOSTS` | the host names the app responds to, comma-separated |
| `HELLO_HTTPS` | `1` when the site is https for good |

```teal file=config.tl
--- The settings of the hello program, read from its environment.

local Secret = require("cosmic.web.secret")
local String = require("cosmic.string")

local record Config
  --- What [`Config.read`] makes.
  record Settings
    --- Signing keys for the session cookie, newest first.
    keys: {string}
    --- The address to listen on.
    host: string
    port: integer
    --- Where the proxy that ends TLS connects from; nil for no proxy.
    proxies?: {string}
    --- The hosts the app responds to; nil for any.
    hosts?: {string}
    --- Whether the site is https for good.
    https: boolean
  end
end

--- The settings `env` holds, or nil and why.
function Config.read(env: {string:string}): Config.Settings?, string
  local keys, why = Secret.parse_keys(env["HELLO_KEYS"] or "", "HELLO_KEYS")
  if keys == nil then return nil, tostring(why) end
  local listen = env["HELLO_LISTEN"] or "127.0.0.1:8080"
  local host, text = listen:match("^(.+):(%d+)$")
  local port: integer? = nil
  if text ~= nil then port = math.tointeger(tonumber(text)) end
  if host == nil or port == nil or port > 65535 then
    return nil, "HELLO_LISTEN: want host:port, such as 127.0.0.1:8080"
  end
  local hosts: {string}? = nil
  local listed = env["HELLO_HOSTS"]
  if listed ~= nil then hosts = String.split(listed, ",") end
  local proxies: {string}? = nil
  local through = env["HELLO_PROXIES"]
  if through ~= nil then proxies = String.split(through, ",") end
  return {
    keys = keys, host = host, port = port, hosts = hosts, proxies = proxies,
    https = env["HELLO_HTTPS"] == "1",
  }, ""
end

return Config
```

## the app

`hello.tl` turns the settings into the app. `HELLO_PROXIES` becomes
`trusted_proxy`, and `HELLO_HOSTS` becomes `trusted_hosts`. See [the
security guide](web-security.md) for both, and for why an app behind a
proxy lists its hosts, since the `Host` header comes from the client.

`HELLO_HTTPS` is for the day the site is https for good. It turns on
HSTS, which a browser keeps for the whole `max_age_seconds`, so it stays
off until then. The session cookie needs no setting, whatever scheme the
app sees behind the proxy. It is `Secure`, and named `__Host-session`
(`__Secure-session` with a `domain`). The browser accepts a `__Host-`
cookie only from a secure origin, for path `/`, and with no `domain`. A
site served over plain http passes `secure = false` to
[`Session.middleware`], or no browser sends the cookie back.

```teal file=hello.tl
--- The hello app: a page that links its stylesheet, and the settings of a deployment.

local Assets = require("cosmic.web.assets")
local Headers = require("cosmic.web.headers")
local Session = require("cosmic.web.session")
local SessionCookie = require("cosmic.web.session.cookie")
local StaticFiles = require("cosmic.web.static")
local Web = require("cosmic.web")

local record Hello
  --- What [`Hello.app`] takes.
  record Options
    --- Signing keys for the session cookie, newest first.
    keys: {string}
    --- Where `/static` comes from; nil for the executable's own files.
    assets?: Assets.Source
    --- Where the proxy that ends TLS connects from; nil for no proxy.
    proxies?: {string}
    --- The hosts the app responds to; nil for any.
    hosts?: {string}
    --- Whether the site is https for good.
    https?: boolean
  end
end

--- The app.
function Hello.app(opts: Hello.Options): Web.App
  local headers: Headers.Options = {}
  if opts.https == true then headers = { hsts = { max_age_seconds = 31536000 } } end
  return Web.app{
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        Session.of(req):set("seen", true)
        return Web.text((assert(req:url_for("static", { path = "app.css" }))))
      end),
      Web.get("/whoami", function(req: Web.Request): Web.Response
        local client = req.client
        return Web.text(req.scheme .. " " .. (if client ~= nil then client.host else "?" end))
      end),
      StaticFiles.mount("/static", { source = opts.assets }),
    },
    middleware = {
      Headers.middleware(headers),
      Session.middleware{ store = SessionCookie.store{ keys = opts.keys } },
    },
    trusted_proxy = opts.proxies,
    trusted_hosts = opts.hosts,
  }
end

return Hello
```

## serving

[`Web.serve`] runs the lifespan, listens, and stops gracefully on
SIGHUP, SIGINT, or SIGTERM. On shutdown, open requests have `grace_ns`
(10 seconds) to finish and the app's hubs close their streams. It
listens where `listeners` says, so the address is a setting rather than
code. `HELLO_LISTEN=0.0.0.0:8080` serves on every interface, and a proxy
on the same machine reaches the default. It also takes:

- **`limits`**: `body_bytes` is 1 MiB for every request to a route
  without its own `body_limit`. An upload route raises its own limit
  there, not this one ([the forms guide](web-forms.md) explains the
  limits a route has).
- **The timeouts**: `head_ns`, `body_ns`, `idle_ns`, and `timeout_ns`. A
  handler runs in its connection's task and must not block the thread.
- **`grace_ns`**: the time requests in flight have once the server
  stops.

The app itself keeps `debug` false, since `debug = true` shows a fault's
stack. `error_pages` and `error_view` make the pages for an error
status. A development app ([`Dev.app`], see the first guide) refuses to
listen beyond the loopback or at a socket file.

```teal file=app.tl
--- The program: configured by its environment. `cosmic app.tl` runs it.

local Config = require("config")
local Env = require("cosmic.env")
local Hello = require("hello")
local Log = require("cosmic.log")
local Net = require("cosmic.net")
local Web = require("cosmic.web")

local log = Log.new("hello")

return function(): integer
  local settings, why = Config.read(Env.all())
  if settings == nil then
    log:complain(why)
    return 2
  end
  local app = Hello.app{
    keys = settings.keys, proxies = settings.proxies,
    hosts = settings.hosts, https = settings.https,
  }
  local ok, trouble = Web.serve(app, { server = {
    listeners = { Net.tcp(settings.host, settings.port) },
    -- The default, written out: an upload route sets its own body_limit.
    limits = { body_bytes = 1024 * 1024 },
  } })
  if not ok then
    log:complain(tostring(trouble))
    return 1
  end
  return 0
end
```

## running it

`cosmic build` prints the path of the program it wrote,
`~/.cache/cosmic/trees/<key>/bin/hello`. `-o` also copies it to a
directory of your choice, under its own name:

```text
cosmic build -o dist
export HELLO_KEYS=$(cosmic -e 'print(require("cosmic.web.secret").generate())')
HELLO_LISTEN=127.0.0.1:8080 ./dist/hello
```

The program prints nothing once it listens, and runs until a signal
stops it. In another shell, `curl http://127.0.0.1:8080/` gets the page.
Make the key once and keep it with the deployment's secrets. A new key
at each start ends every session. Without `HELLO_KEYS`, the program
exits 2 and reports that the variable is not set and which command makes
a key.

Copy `dist/hello` to the server and set the same variables where the
service manager keeps a service's environment. The executable needs no
`cosmic` and no source tree.

## at Cloudflare

A program in your project, [`cmd/deploy/main.tl`], deploys the app to
Cloudflare as a Worker built for wasm, with no server to manage. The
program declares what to deploy, and [`cosmic.cloudflare`] does the
work:

```text
local Cloudflare = require("cosmic.cloudflare")

local app: Cloudflare.App = {
  name = "hello",
  workers = {
    { name = "hello", program = "cmd/hello", secrets = { "HELLO_KEYS" },
      variables = { HELLO_PROXIES = "loopback", HELLO_HTTPS = "1" } },
  },
}

return function(argv: {string}): integer return Cloudflare.main(app, argv) end
```

The deploy needs your account ID, a token that can edit Workers Scripts,
and each secret's value on the first run. It prints the address:

```text
export CLOUDFLARE_ACCOUNT_ID=... CLOUDFLARE_API_TOKEN=...
export HELLO_KEYS=$(cosmic -e 'print(require("cosmic.web.secret").generate())')
cosmic cmd/deploy/main.tl
```

After a change, running the same command updates only what changed and
keeps the secrets and the program's files.
`cosmic cmd/deploy/main.tl --plan` only prints what it would do.
`cosmic build cmd/deploy` makes one executable that carries the built
Workers. You can then deploy the exact build that you tested, and the
machine you deploy from needs no cosmic. A program that runs on
Cloudflare as well as on a server follows these rules:

- Keep files under the working directory, `/data`. A SQLite database
  works there, and a response goes out only after its writes are saved.
- Cloudflare stops the Worker with no signal when idle, so the app's
  `lifespan` does not clean up and anything kept only in memory is lost.
- An event stream holds the Worker in memory, and Cloudflare counts that
  time. A WebSocket does not reach it.

By default, one copy runs for the whole world because it holds the
files. With `copies = "near"`, each Cloudflare location where visitors
connect runs its own copy, as near to them as Cloudflare hosts it. Those
copies keep no files, so data that must persist goes to a shared store:
a D1 database ([`cosmic.cloudflare.d1`]), which is SQLite, or a KV
namespace ([`cosmic.cloudflare.kv`]) for data read often and written
seldom. The Worker lists them, and the deploy creates any that do not
exist:

```text
{ name = "hello", program = "cmd/hello", copies = "near",
  d1 = { DB = "hello" }, kv = { CACHE = "hello-cache" } },
```

`D1.named("DB")` and `Kv.named("CACHE")` open them. Both modules also
work on a server, where `DB` holds the store's address at Cloudflare's
API. A deploy deletes no store and no Worker. Instead, it prints what
the app does not list, and `--delete d1/hello` deletes that store.

## the tests

The tests check the fingerprint, the settings, and what the proxy and https
options change.

```teal file=hello_test.tl
local Assets = require("cosmic.web.assets")
local Config = require("config")
local Hello = require("hello")
local Net = require("cosmic.net")
local Secret = require("cosmic.web.secret")
local Web = require("cosmic.web")

--- The options of an app with a fresh key, with the settings of a deployment as given.
local function options(proxies?: {string}, hosts?: {string}, https?: boolean): Hello.Options
  return {
    keys = { Secret.generate() },
    assets = Assets.memory({ ["app.css"] = "body { margin: 0 }" }),
    proxies = proxies,
    hosts = hosts,
    https = https,
  }
end

local function test_a_page_links_the_fingerprinted_stylesheet()
  local client = Web.test_client(Hello.app(options()))
  local url = client:get("/"):text()
  assert(url:find("^/static/app%.%x%x%x%x%x%x%x%x%x%x%.css$"), url)
  local fetched = client:get(url)
  assert(fetched.status == 200 and (fetched.headers["cache-control"] or ""):find("immutable", 1, true) ~= nil)
  assert(client:get("/static/app.css").status == 200, "the plain name still works")
  assert(client:get("/static/app.0000000000.css").status == 404, "a stale fingerprint is a 404")
end

local function test_the_settings_are_read_from_the_environment()
  local key = Secret.generate()
  local settings = assert(Config.read({ HELLO_KEYS = key }))
  assert(settings.host == "127.0.0.1" and settings.port == 8080 and settings.proxies == nil)
  local set = assert(Config.read({ HELLO_KEYS = key, HELLO_LISTEN = "0.0.0.0:9000",
    HELLO_PROXIES = "10.0.0.2,10.0.1.0/24", HELLO_HOSTS = "a.example,b.example", HELLO_HTTPS = "1" }))
  assert(set.host == "0.0.0.0" and set.port == 9000 and set.https)
  local hosts, proxies = set.hosts, set.proxies
  assert(hosts ~= nil and #hosts == 2 and hosts[2] == "b.example")
  assert(proxies ~= nil and #proxies == 2 and proxies[2] == "10.0.1.0/24")
  local none, why = Config.read({})
  assert(none == nil and why:find("HELLO_KEYS is not set", 1, true) ~= nil, why)
  assert(Config.read({ HELLO_KEYS = key, HELLO_LISTEN = "nowhere" }) == nil)
end

local function test_a_proxy_is_believed_only_when_named()
  local seen = { ["X-Forwarded-Proto"] = "https", ["X-Forwarded-For"] = "203.0.113.9" }
  local behind = Web.test_client(Hello.app(options({ "loopback" })))
  assert(behind:get("/whoami", { headers = seen }):text() == "https 203.0.113.9")
  local direct = behind:get("/whoami", { headers = seen, peer = Net.tcp("192.0.2.7", 1) }):text()
  assert(direct == "http 192.0.2.7", "a client that reaches the app past the proxy is itself")
  local alone = Web.test_client(Hello.app(options())):get("/whoami", { headers = seen }):text()
  assert(alone:find("^http "), "a header nobody vouched for is ignored")
end

local function test_only_the_named_hosts_are_answered()
  local client = Web.test_client(Hello.app(options(nil, { "hello.example.com" })))
  assert(client:get("/", { headers = { Host = "hello.example.com" } }).status == 200)
  assert(client:get("/", { headers = { Host = "evil.example" } }).status == 400)
end

local function test_https_for_good_turns_on_hsts_and_the_cookie_is_always_secure()
  local plain = Web.test_client(Hello.app(options())):get("/")
  assert(plain.headers["strict-transport-security"] == nil)
  assert((plain.headers["set-cookie"] or ""):find("^__Host%-session=.*; Secure") ~= nil)
  local client = Web.test_client(Hello.app(options({ "loopback" }, nil, true)))
  local reply = client:get("/", { headers = { ["X-Forwarded-Proto"] = "https" } })
  assert(reply.headers["strict-transport-security"] == "max-age=31536000")
  assert((reply.headers["set-cookie"] or ""):find("^__Host%-session=") ~= nil)
end
```

`cosmic test` builds the project and runs the file. `--quiet` leaves out the
figures of a run that passes.

```sh
cosmic test --quiet
```

```output
test: 5 tests passed
```

[`Assets.directory`]: ../../cosmic/web/assets.tl
[`Assets.embedded`]: ../../cosmic/web/assets.tl
[`Assets.memory`]: ../../cosmic/web/assets.tl
[`cmd/deploy/main.tl`]: ../../cmd/deploy/main.tl
[`cosmic.cloudflare.d1`]: ../../cosmic/cloudflare/d1.tl
[`cosmic.cloudflare.kv`]: ../../cosmic/cloudflare/kv.tl
[`cosmic.cloudflare`]: ../../cosmic/cloudflare/init.tl
[`cosmic.web`]: ../../cosmic/web/init.tl
[`Dev.app`]: ../../cosmic/web/dev.tl
[`Server.ServeSpec.compress`]: ../../cosmic/http/server.tl
[`Session.middleware`]: ../../cosmic/web/session/init.tl
[`StaticFiles.mount`]: ../../cosmic/web/static.tl
[`Web.serve`]: ../../cosmic/web/init.tl
