--- An application at Cloudflare: the Workers that should be there, and the D1 databases and KV namespaces that they use. A
--- project says it in a program of its own, such as `cmd/deploy/main.tl`, and [`Cloudflare.main`] makes what is there agree with it.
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
--- The names are those that Cloudflare shows. `cosmic cmd/deploy/main.tl --plan` says what differs and changes nothing, and
--- without `--plan` that is made: a store or a Worker that is not there, a program or files that changed, a variable. So run it
--- again after a change, or where one stopped halfway. A Worker that somebody changed by hand, or took back to an older version,
--- is made again too. It prints the address of each Worker, `https://<name>.<account's subdomain>.workers.dev`, which anybody can
--- reach: what is private needs a sign-in of the program's own.
---
--- `cosmic build cmd/deploy` makes one file of it that carries each program its Workers run, built for wasm, and deploys them
--- from a machine with no `cosmic`. For that the source writes out each `program`, as a `require` does its module: one that is
--- put together as it runs is not found, which the deploy says before it changes anything. Files are read from the disk as it deploys.
---
--- It reads the account from CLOUDFLARE_ACCOUNT_ID and from CLOUDFLARE_API_TOKEN a token that may edit Workers Scripts, and D1 and
--- Workers KV Storage where the app has any. The value of a secret comes from the variable of that name here, where the Worker has
--- none yet. `--secret NAME` puts the value that it has now in place of the old one. Cloudflare shows nobody the value of a
--- secret, so a deploy cannot see that it differs.
---
--- Nothing is deleted. What the app no longer names stays as it is, and a line that starts with `?` tells of it.
--- `--delete d1/<name>`, or `kv/` or `worker/`, deletes it, with all that it holds, and there is no way back. A store that a Worker
--- of the account still uses is refused. One that no Worker uses any more is told of only once, and what uses one outside of the
--- account's Workers, as a Pages project, is not seen. A Worker that another way put there, or another app, is never written over.
---
--- What a program finds there:
---
--- - It is a web server, as one of [`Web.serve`] or [`Server.serve`]: each request comes to the first port it listens at,
---   on the loopback, as from a proxy (`trusted_proxy = { "loopback" }`). A WebSocket does not.
--- - One copy of it runs for the whole world. It keeps its files in /data, its working directory and HOME,
---   and a SQLite database works there. All else is gone at the next start.
--- - With `copies = "near"`, each place where people come in at Cloudflare has a copy of its own, as near as
---   Cloudflare hosts them, so an answer has a short way.
---   No file is kept, in /data neither: what is to stay goes to a store that the copies share. With `one` again, the files that
---   it had before are back.
--- - [`cosmic.cloudflare.d1`] opens its databases, and [`cosmic.cloudflare.kv`] its namespaces.
--- - It is stopped with no signal soon after its last request, and starts again with the next. So work that waits for a time
---   of its own is not done while nobody asks.
--- - It has 128 MB of memory, and no programs, users or sockets that others reach.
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

--- Makes what is at Cloudflare agree with `app`, as the words `argv` of the line ask, and returns the exit code: 0 where all is
--- in place; 2 where it refuses the line; 5 where `app` cannot be there, a variable is not set, a name is taken, a program does not
--- build, or Cloudflare refuses.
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
