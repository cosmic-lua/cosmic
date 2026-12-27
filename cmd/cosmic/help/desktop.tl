--- `cosmic desktop [--listen host:port]`: serves a desktop that runs in a browser tab, until a signal stops it. Open the
--- address that it prints. The page has terminals, files, windows and an agent, and all that they run is this cosmic, as
--- WebAssembly in the tab: nothing runs on the machine that serves it. It is the page of https://use.cosmic.as.
---
--- The cosmic has the whole page in it, so it needs no network. The tab keeps its files in the browser, under the address of
--- the page: with another port the desktop starts empty, and the files are there again at the old one.
---
--- It has pages to read too, with no desktop: /docs, /errors, /guides and /help, where `/docs/cosmic.csv` or `/errors/nil_not_allowed`
--- shows what `cosmic docs` says of that name, and with `.md` after it as Markdown.
---
--- A desktop has commands of its own, which run only in one of its terminals:
---
--- - `status` prints the version, whether there is a newer one, and how the lock, the networks and the store stand.
---   `update` loads the newer version. Windows and files come back; what runs in them ends, after a question.
--- - `lock` makes a passkey, which the page asks for each time it loads. The files and keys are encrypted in the browser
---   either way, but with no lock the key that opens them lies beside them. Nobody can open a locked desktop without its
---   passkey. `unlock` removes the lock.
--- - `list` prints the desktops of this browser, each with its address. Each has its own files, keys and lock. The address
---   `/#new` makes another one.
--- - `erase` removes this desktop, its files and keys. A stored copy stays in the store.
--- - `download` saves this cosmic as one file that holds the desktop, sealed under a key that the page shows once: the files,
---   200 MB at most, the windows, and the keys of models and of GitHub. `sh my-cosmic desktop` serves it on macOS or Linux, asks for the
---   key and goes on from there, in a browser that has no desktop at this address yet. Whoever has the file and the key has all of it, and what
---   `pack` makes of the file holds it too. The two do not follow each other, and the new one is a new machine to a tailnet.
--- - `hosts` prints the hosts that programs may reach. The first connection to a host asks, whichever program makes it, and a yes holds for
---   every program. A host after `plain` may be reached without encryption. `hosts forget` removes each yes, as
---   another network does; open connections stay.
---   `hosts auto` prints whether auto mode is on, and `on` or `off` sets it, until the other is typed: a small model then answers for an agent,
---   from what the agent was asked for and the code it runs. It allows one step, refuses it, or asks. It does not answer for a host that was refused
---   before, nor for an app.
---
--- `store` keeps the desktop on cosmic's own server, for other devices. It is encrypted on this device, and only the passkey opens it: a lost
--- passkey means a lost desktop.
---
--- - `store` prints how the store stands, and which passkey opens it.
--- - `store on` begins, with an invite code; `store ask` asks the owner of the server for one. An open desktop is then saved
---   about once a minute, where something changed, and `store save` saves at once.
--- - `store open` says how to open the stored desktop on another device. `store open --here` puts it in the place of this one,
---   and keeps the files that only this one has in a folder.
--- - `store off` deletes the stored desktop. What each device has stays there.
--- - `store key <name>` changes to the key that another device had for the service, where two devices had different ones.
--- - `store invite <name>` prints a link that lets one person store a desktop. It works once, for 7 days. `--drop` ends it, and
---   deletes the desktop that it stored. `store invites` lists them. Both are for the owner of the server.
---
--- The keys of a tailnet's machine are not stored. Where two devices changed apart, the page asks which one goes on, and keeps the files that
--- changed on the other in a folder.
---
--- `feedback <words>` sends words to the owner of that server, from a desktop that is stored there. It shows all that is sent, and asks first.
--- Only the owner can read them; the server sees the invite, the time and the size. The owner lists them with `feedback`, prints
--- one with `feedback <number>`, deletes it with `--done`, and answers one that asks for an invite with `--invite <name>`.
--- What the owner sends stands in the same list, as from `you`.
---
--- It listens at 127.0.0.1:8088. Another machine reaches the page only over https, since a browser gives a page over plain
--- http no storage of its own: put a server with a certificate in front, or `tailscale serve` of Tailscale's own program.
---
--- It exits 0 when a signal stops it, 5 where it cannot listen or this cosmic has no core for wasm (one that was booted for its own system alone),
--- and 2 on a command line it refuses. A command of the desktop exits 0 when it did what was asked, 1 when the answer to its
--- question was no, 2 on a line it refuses, 5 when it could not, and 130 on Ctrl-C.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "serve a desktop in a browser tab",
  usage = "[--listen host:port] | <command> ...",
  examples = {
    { line = "", about = "a desktop at http://localhost:8088" },
    { line = "status", about = "in a terminal of the desktop: its version, lock, networks and store" },
  },
  subcommands = {
    serve = { typed = "", about = "serve a desktop until a signal stops it", usage = "[--listen host:port]",
      spec = {
        ["--listen"] = { value = "host:port", default = "127.0.0.1:8088", about = "where to serve it, a numeric address" },
      } },
    status = { about = "the version, lock, networks, store and running programs of this desktop", usage = "" },
    update = { about = "load the newest version", usage = "" },
    lock = { about = "lock this desktop with a passkey", usage = "" },
    unlock = { about = "remove the lock", usage = "" },
    list = { about = "the desktops of this browser", usage = "" },
    erase = { about = "erase this desktop, its files and keys", usage = "" },
    download = { about = "save this cosmic with the desktop in it, as one file", usage = "" },
    hosts = { about = "the hosts that programs may reach", usage = "[forget | auto [on|off]]",
      subcommands = {
        list = { typed = "", about = "the hosts that programs may reach", usage = "" },
        forget = { about = "ask again for each host", usage = "" },
        auto = { about = "print or set whether a small model answers for an agent, until it is set off", usage = "[on|off]" },
      } },
    store = { about = "keep this desktop for other devices", usage = "[ask|invite|invites|key|off|on|open|save] ...",
      subcommands = {
        status = { typed = "", about = "how the store stands", usage = "" },
        ask = { about = "ask for an invite", usage = "" },
        on = { about = "store this desktop, with an invite code", usage = "" },
        save = { about = "save now", usage = "" },
        open = { about = "how to open the stored desktop on another device", usage = "[--here]",
          spec = { ["--here"] = { about = "open it in the place of this one" } } },
        off = { about = "delete the stored desktop", usage = "" },
        key = { about = "use the key that another device had", usage = "<anthropic|openai|openrouter|github>" },
        invite = { about = "a link that lets one person store a desktop", usage = "[--drop] <name>",
          spec = { ["--drop"] = { about = "end the invite, and delete what it stored" } } },
        invites = { about = "each invite, and what it stored", usage = "" },
      } },
    feedback = { about = "tell the owner of the store what you think", usage = "[words... | [--done | --invite name] number]",
      spec = {
        ["--done"] = { about = "delete the one with this number" },
        ["--invite"] = { value = "name", about = "invite whoever asked, under this name" },
      } },
  },
}

return command
