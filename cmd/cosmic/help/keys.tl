--- `cosmic keys` lists the keys that you keep: those of model providers and other hosts, and the sign-ins to Claude and GitHub. It
--- shows no secret. `cosmic keys add NAME` adds one, and `cosmic keys delete NAME` deletes it.
---
---     cosmic keys
---     cosmic keys add anthropic
---     cosmic keys add github
---     cosmic keys delete anthropic
---
--- They are in `~/.config/cosmic/keys.db`, which you alone can read. `cosmic agent` uses them if its environment sets none,
--- and its sandboxed tools cannot read them. The programs of a `cosmic machine` with no `--name` can use all of them, and cannot read them either:
--- they have the same keys as the service `/dev/machine/factotum` ([`cosmic.factotum.srv`]).
---
--- `NAME` is one of these:
---
--- - `anthropic`, `openai`, `gemini` or `openrouter`: the API key of that model provider.
--- - `claude`: the token with which Claude Code uses your Claude subscription, for `cosmic agent ask --model claude/opus` and
---   `cosmic serve agent`. Run `claude setup-token`, and give `add` the token that it prints. It lasts a year. Without it,
---   Claude Code uses its own sign-in on this computer.
--- - `github`: a sign-in with cosmic's GitHub App. Enter the shown code on GitHub's page, and choose the App's repositories at
---   the address that it prints. `--app ID` signs in with your own App that has that client id. A run of the agent keeps
---   its starting token. GitHub expires that token after 1 to 8 hours unless the App's "Expire user authorization tokens"
---   is off.
--- - The name of a host, such as `api.example.com`: a key that the programs of `cosmic machine` can use there.
---   That for `controlplane.tailscale.com` is an auth key, with which this computer joins your tailnet without a sign-in
---   ([`cmd.cosmic.help.tailscale`]).
---
--- `add` prompts for the key without echoing it, or reads a line from standard input, so the key stays out of the history
--- of your shell. At a terminal, `add openrouter` also prints a sign-in page, and accepts the code from that page instead of
--- a key. A new key does not replace the one that is there: delete that one first.
---
--- `cosmic keys serve <file>` gives a web page the keys in the database `file`, and not your own, by messages on its standard streams until
--- its input ends ([`cosmic.factotum.page`]). `keys.mjs` starts it, in a part of the page that no program of the page can read. An app also
--- starts it to delete a key while its machine runs: it writes the line `{"id":"1","delete":"HOST"}`. With `--encrypted`, the key of the
--- file is the first 32 bytes of standard input.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "list, add or delete your API keys",
  usage = "[add [--app id] NAME | delete NAME | serve [--encrypted] <file>]",
  examples = {
    { line = "", about = "list which keys are set" },
    { line = "add anthropic", about = "ask for an API key, and keep it" },
    { line = "add claude", about = "ask for the token of claude setup-token, and keep it" },
    { line = "add github", about = "sign in to GitHub with a code" },
    { line = "delete api.example.com", about = "delete the key for a host" },
  },
  subcommands = {
    list = { typed = "", about = "list which keys are set, and where", usage = "[add [--app id] NAME | delete NAME | serve [--encrypted] <file>]" },
    add = { about = "add the key of a provider (anthropic, openai, gemini, openrouter) or a host, or the token for your Claude subscription (claude), asked for and not shown, or sign in to github",
      usage = "[--app id] NAME",
      spec = { ["--app"] = { value = "id", about = "sign in with this GitHub App client id instead of cosmic's" } } },
    delete = { about = "delete the key of a provider or a host, or the sign-in to github", usage = "NAME" },
    serve = { about = "serve the keys in a file to a web page, by messages on standard input and output", usage = "[--encrypted] <file>",
      spec = { ["--encrypted"] = { about = "the file is encrypted: its key is the first 32 bytes of standard input" } } },
  },
}

return command
