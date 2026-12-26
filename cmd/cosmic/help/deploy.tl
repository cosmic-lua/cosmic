--- `cosmic deploy` puts the project at Cloudflare as its file `cloudflare.tl` says ([`cosmic.cloudflare`]): programs, built for
--- wasm, and folders of files, each as a Worker, and the D1 databases and KV namespaces that they use. It asks Cloudflare what is
--- there, says what differs, and makes only that. So run it again after a change, or where one stopped halfway.
--- `cosmic deploy --plan` says it and changes nothing. With no such file, `cosmic deploy cmd/<program>` puts one program there.
--- A Worker that somebody changed by hand, or took back to an older version, is made again as the file says.
---
--- It prints the address of each Worker, `https://<name>.<account's subdomain>.workers.dev`. Anybody can reach that: what is
--- private needs a sign-in of the program's own. A Worker with `workers_dev = false` has none.
---
--- It reads the account from CLOUDFLARE_ACCOUNT_ID and from CLOUDFLARE_API_TOKEN a token that may edit Workers Scripts, and D1 and
--- Workers KV Storage where the project has any. The value of a secret comes from the variable of that name here, where the
--- Worker has none yet. `--secret NAME` puts the value that it has now in place of the old one. Cloudflare shows nobody the value
--- of a secret, so a deploy cannot see that it differs.
---
--- Nothing is deleted. What the file no longer names stays as it is, and a line that starts with `?` tells of it.
--- `cosmic deploy --delete d1/<name>`, or `kv/` or `worker/`, deletes it, with all that it holds, and there is no way back. A
--- store that a Worker of the account still uses is refused. A database that no Worker uses any more is told of only once,
--- and what uses one outside of the account's Workers, as a Pages project, is not seen.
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
---
--- A Worker of that name that another way put there, or another app, is refused, never written over. One that a line put there with
--- no file is of no app: the same line puts another program in its place, and the first app that has a Worker of that name takes
--- it over with its files. A program of cosmic's own tree is refused.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "make Cloudflare agree with cloudflare.tl",
  usage = "[--plan] [--secret <NAME>]... [--delete <kind/name>] [[--name <name>] cmd/<program>]",
  examples = {
    { line = "--plan", about = "say what differs from cloudflare.tl, and change nothing" },
    { line = "--secret KEY", about = "make it agree, with the value that KEY has here" },
    { line = "cmd/hello", about = "with no cloudflare.tl: put it at https://hello.<subdomain>.workers.dev" },
  },
  spec = {
    ["--plan"] = { about = "say what would be done, and change nothing" },
    ["--secret"] = { value = "NAME", about = "set this secret anew, to the value of the variable here; repeat for more" },
    ["--delete"] = { value = "kind/name", about = "delete worker/NAME, d1/NAME or kv/NAME, which cloudflare.tl no longer has" },
    ["--name"] = { value = "name", about = "the Worker's name, where the line names a program; the program's when not given" },
  },
}

return command
