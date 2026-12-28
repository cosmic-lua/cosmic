--- An application on Cloudflare: its Workers, and the D1 databases and KV namespaces they use. A project defines it
--- in a program such as [`cmd/deploy/main.tl`], and [`Cloudflare.main`] syncs Cloudflare to match.
---
---     local Cloudflare = require("cosmic.cloudflare")
---
---     local app: Cloudflare.App = {
---       name = "notes",
---       workers = {
---         { name = "notes-api", program = "cmd/api", copies = "near", secrets = { "KEY" },
---           d1 = { DB = "notes" }, kv = { CACHE = "notes-cache" } },
---         { name = "notes-site", files = "site/out" },
---       },
---     }
---
---     return function(argv: {string}): integer return Cloudflare.main(app, argv) end
---
--- Names match those shown in Cloudflare. `cosmic cmd/deploy/main.tl --plan` shows what differs without making
--- changes. Without `--plan`, it applies those changes: creating missing stores or Workers, updating changed
--- programs, files or variables, and redeploying any Worker changed by hand or rolled back. Run it again after a
--- change or an interrupted deploy. It prints each Worker's address,
--- `https://<name>.<account's subdomain>.workers.dev`. Anyone can reach that address, so the program must handle
--- sign-in for anything private.
---
--- `cosmic build cmd/deploy` produces a single file that bundles each Worker's program compiled to wasm, so you can
--- deploy from a machine without `cosmic`. Each `program` must be written as a literal string in the source, like a
--- `require` argument. A path built at runtime is not found, and the deploy reports this before changing anything.
--- Files are read from disk during deployment.
---
--- The deploy reads the account ID from CLOUDFLARE_ACCOUNT_ID and the API token from CLOUDFLARE_API_TOKEN. The token
--- needs permission to edit Workers Scripts, and D1 or Workers KV Storage when the app uses them. When a Worker does
--- not yet have a secret, its value comes from the environment variable of the same name. `--secret NAME` replaces an
--- existing secret with the variable's current value. Cloudflare does not expose secret values, so a deploy cannot
--- detect changes to them.
---
--- Nothing is deleted automatically. Resources that are not in the app stay in place, and a line starting with `?`
--- lists them. `--delete d1/<name>` (or `kv/` or `worker/`) permanently deletes a resource and all its data. Deletion
--- is refused if any Worker in the account still uses the store. A store that no Worker uses is reported only once,
--- and uses outside the account's Workers (such as a Pages project) are not detected. A Worker created by another app
--- or outside cosmic is never overwritten.
---
--- Runtime environment for a Worker program:
---
--- - It runs as a web server using [`Web.serve`] or [`Server.serve`]. Each request arrives at the first loopback port
---   it listens on, as from a proxy (`trusted_proxy = { "loopback" }`). WebSockets are not supported.
--- - By default, one copy runs globally. It keeps files in /data (its working directory and HOME), where SQLite
---   databases work. Everything outside /data is lost on restart.
--- - With `copies = "near"`, Cloudflare runs a copy near each incoming request to reduce latency. No files persist,
---   including in /data; use a shared store for persistent data. Switching back to `one` restores the previous /data
---   files.
--- - [`cosmic.cloudflare.d1`] opens its databases, and [`cosmic.cloudflare.kv`] opens its namespaces.
--- - It stops without a signal soon after its last request and starts again on the next request. Background timers do
---   not run while idle.
--- - It has 128 MB of memory and no external programs, users, or externally reachable sockets.
--- @public

local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local deploy = require("cosmic.cloudflare.deploy")
local definition = require("cosmic.cloudflare.definition")

local record Cloudflare
  type App = definition.App
  type Worker = definition.Worker
  type Copies = definition.Copies
  type HtmlHandling = definition.HtmlHandling
  type NotFoundHandling = definition.NotFoundHandling
end

--- Syncs Cloudflare with `app` according to command-line arguments `argv` and returns an exit code: 0 on success, 2
--- on invalid arguments, or 5 if `app` is invalid, a variable is unset, a name is taken, a program fails to build, or
--- Cloudflare rejects the request.
function Cloudflare.main(app: Cloudflare.App, argv: {string}): integer
  local world = deploy.world(Env.all())
  local fit, why = definition.check(app)
  if fit == nil then
    world.err("deploy: " .. tostring(why))
    return Flags.UNDONE
  end
  return deploy.run(fit, argv, world)
end

return Cloudflare
