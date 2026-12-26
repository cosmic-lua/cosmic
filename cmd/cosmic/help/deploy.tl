--- `cosmic deploy [--near] [--name <name>] [--env NAME]... [--d1 NAME=<id>]... [--kv NAME=<id>]... cmd/<program>`:
--- builds a web server of the project for wasm and puts it at Cloudflare as a Worker, at
--- `https://<name>.<account's subdomain>.workers.dev`, which it prints. Run it again to put a new build in the old one's place,
--- with the same files. Anybody can reach the address: what is private needs a sign-in of the program's own.
---
--- It reads the account from CLOUDFLARE_ACCOUNT_ID and a token that may edit Workers Scripts from CLOUDFLARE_API_TOKEN.
--- `--env NAME` gives the program the variable NAME with the value that it has here, as a secret of the Worker. Later deploys keep
--- it, so name it again only to change it; Cloudflare's dashboard takes one away.
---
--- What the program finds there:
---
--- - It is a web server, as one of [`Web.serve`] or [`Server.serve`]: each request comes to the first port it listens at,
---   on the loopback, as from a proxy (`trusted_proxy = { "loopback" }`). A WebSocket does not.
--- - One copy of it runs for the whole world. It keeps its files in /data, its working directory and HOME,
---   and a SQLite database works there. All else is gone at the next start.
--- - With `--near`, each place where people come in at Cloudflare has a copy of its own, as near as
---   Cloudflare hosts them, so an answer has a short way.
---   No file is kept, in /data neither: what is to stay goes to a store that the copies share. Every deploy says
---   which it is: one with no `--near` after it is one copy again, with the files that it had.
--- - `--d1 DB=<id>` gives it a D1 database, which [`cosmic.cloudflare.d1`] opens, and `--kv CACHE=<id>` a KV namespace, which
---   [`cosmic.cloudflare.kv`] opens. Later deploys keep them.
--- - It is stopped with no signal soon after its last request, and starts again with the next. So work that waits for a time
---   of its own is not done while nobody asks.
--- - It has 128 MB of memory, and no programs, users or sockets that others reach.
---
--- A Worker of that name that another way put there is refused, never written over. So is a program of cosmic's own tree.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "put a web server at Cloudflare, as a Worker",
  usage = "[--near] [--name <name>] [--env <NAME>]... [--d1 <NAME=id>]... [--kv <NAME=id>]... cmd/<program>",
  examples = {
    { line = "cmd/hello", about = "put it at https://hello.<subdomain>.workers.dev" },
    { line = "--name hello-trial --env HELLO_KEYS cmd/hello", about = "by another name, with the value HELLO_KEYS has here" },
  },
  spec = {
    ["--near"] = { about = "run a copy near whoever asks, with no files kept" },
    ["--name"] = { value = "name", about = "the Worker's name: lower-case letters, digits and hyphens; the program's when not given" },
    ["--d1"] = { value = "NAME=id", about = "give the program a D1 database, which D1.named(NAME) opens; repeat for more" },
    ["--kv"] = { value = "NAME=id", about = "give the program a KV namespace, which Kv.named(NAME) opens; repeat for more" },
    ["--env"] = { value = "NAME", about = "give the program this variable, as a secret that later deploys keep; repeat for more" },
  },
}

return command
