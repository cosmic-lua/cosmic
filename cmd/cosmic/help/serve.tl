--- `cosmic serve NAME` serves something of this computer as files, for other programs, until a signal comes:
---
---     cosmic serve claude
---     cosmic serve agent --commands
---     cosmic serve unix --port 5642
---
--- The files are at the socket of the service `NAME` ([`Service.run`]). In `cosmic sh`,
--- `mount ~/.local/state/cosmic/srv/NAME.sock /n/NAME` has them, or `mount /srv/NAME /n/NAME` if a program of a
--- `cosmic machine` serves them. `cosmic machine --page 8100 --service NAME` gives them to a page. `README` there says what
--- each file is.
---
--- `cosmic machine --name lab serve claude` runs one in the machine `lab`. Other programs of this computer have it with
--- `mount ~/.local/state/cosmic/machines/lab/srv/claude /n/claude`.
---
--- - `claude` is the Claude Code of this computer, with its own sign-in ([`cosmic.agent.claude_code.srv`]). If
---   `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` is in the environment, it uses that in place of the sign-in. In a `cosmic machine`
---   with a disk too, it has the home folder of the computer, and its own tools do not find the files on the disk.
--- - `agent` is conversations with `cosmic agent` ([`cosmic.agent.srv`]), with your keys. They are sessions of sessions.db, so
---   `cosmic agent show` and `cosmic agent chat --session` have them too. Those that `cosmic agent ask` and `chat` start
---   are not there. A model such as `opus` answers, or `claude/opus`, which is the Claude Code of this computer. It does
---   not get a key that `cosmic keys` keeps, so with the key there `opus` uses it, and `claude/opus` uses its own sign-in.
---   The sandbox options hold the tools of a model such as `opus`, in the folder that the conversation names. They do not hold those of
---   `claude/opus`. MCP servers and GitHub are not there. In a `cosmic machine` with a disk, the tools work in a folder of the
---   disk only with `--sandbox off`, because a program in a sandbox does not have the disk.
--- - `cmd` is the commands of this computer ([`cosmic.child.srv`]): who connects can run any program with your rights.
---   For other machines of the tailnet, `cosmic tailscale machine` serves the same files.
--- - `unix` is the Unix sockets of this computer ([`cosmic.net.unix.srv`]): who connects can connect to each socket that you
---   can, such as the one of an agent for SSH keys.
---
--- `--port 5640` also offers the service at that port to the other machines of the tailnet of this computer, for as long as the
--- command runs. In `cosmic sh` there, `mount tcp://HOST:5640 /n/NAME` has the files. Everyone who can connect, by the policy of
--- the tailnet, can then do all that the files allow. With `claude` and `agent`, they use your account or your keys, and can have
--- programs run here. The sandbox options of `agent` hold its tools, but not those of `claude/opus`. `cmd` has no `--port`.
---
--- `--hostname agent` offers the service as a machine of its own, named `agent`, in the tailnet, whichever computer runs it. That
--- computer needs no Tailscale: without it, it mounts the socket, and not the address. Each machine of the tailnet has the service by
--- one line, such as `mount tcp://agent:564 /mnt/agent`. The first time, the command prints an address where you sign the node in. With
--- an auth key (`cosmic keys add controlplane.tailscale.com`), you need not. The node keeps its keys in
--- `~/.local/share/cosmic/tailnet/agent`. Without `--port`, it has port 564. To run the service on another computer, move that folder
--- there. Otherwise, or if the tailnet has another machine with that name, the new node gets a name such as `agent-1`: the command
--- prints the name that it has.
---
--- A service of your own is a program that calls [`Service.run`]: start it with `cosmic notes.tl`.
--- `cosmic docs file-service` shows how to write one.
--- @public

local Agent = require("cmd.cosmic.help.agent")
local Flags = require("cosmic.flags")

local port: Flags.Option = { value = "port", integer = { min = 1, max = 65535 },
  about = "offer it at this port to the other machines of the tailnet too; who can connect can do all that the files allow" }

local hostname: Flags.Option = { value = "name",
  about = "offer it as a machine of its own with this name in the tailnet, at port 564 or --port; needs no Tailscale here" }

local only_port: {string: Flags.Option} = { ["--port"] = port, ["--hostname"] = hostname }

--- The options that hold the tools of the agent are those of `cosmic agent policy`, which shows what they give.
local held: mut {string: Flags.Option} = { ["--port"] = port, ["--hostname"] = hostname }
for name, option in pairs(Agent.subcommands!["policy"]!.spec!) do
  if option is Flags.Option then held[name] = option end
end

local command: Flags.Command = {
  about = "serve an agent, commands or sockets as files",
  examples = {
    { line = "claude", about = "give the Claude Code of this computer to other programs here" },
    { line = "claude --port 5640", about = "offer it to your other machines too" },
    { line = "agent --port 5641", about = "offer conversations with the agent of this computer to them" },
    { line = "agent --hostname agent", about = "the same, as a machine named agent: each machine mounts tcp://agent:564 at /mnt/agent" },
  },
  subcommands = {
    agent = { about = "serve conversations with `cosmic agent`, with your keys", usage = "[options]", spec = held },
    claude = { about = "serve the Claude Code of this computer, with the key or the sign-in that it has", usage = "[options]", spec = only_port },
    cmd = { about = "serve the commands of this computer: who connects can run any program as you" },
    unix = { about = "serve the Unix sockets of this computer: who connects can use each one that you can", usage = "[options]", spec = only_port },
  },
}

return command
