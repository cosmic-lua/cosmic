--- `cosmic agent ask [prompt...] | <chat|key|model|policy|prompt|resume|rpc|serve|sessions|show> ...`: a small coding
--- agent, after pi. It pairs Claude or another model with one tool, run. The run tool checks and runs snippets in the
--- cosmic environment in a worker kept for the session. Those snippets read, edit and write files, run programs
--- allowed by `--commands`, and query what the agent has kept. Every snippet runs in a sandbox.
---
--- To start, go to your working directory and set a provider's API key: `ANTHROPIC_API_KEY` (Claude; for other
--- credentials, see `cosmic docs cosmic.agent.auth`), `OPENAI_API_KEY` (GPT models, including Codex),
--- `GEMINI_API_KEY` (Google) or `OPENROUTER_API_KEY` (models from many makers). Or keep one with `cosmic agent key`:
---
---     cosmic agent ask 'what does this repository do?'
---     cosmic agent chat                      a conversation, a prompt a line
---     cosmic agent sessions                  what was kept, newest first
---     cosmic agent ask --continue 'and now?' go on with the newest session here
---
--- Commands:
---
--- - `ask [prompt...]` runs one prompt to the end. The prompt comes from the given words, or from all of standard
---   input. A word `-` stands for standard input (`cat log | cosmic agent ask 'why does this fail:' -`).
---   `--image path` attaches an image (PNG, JPEG, GIF or WebP, up to 32 MiB), scaling down large images first. Repeat
---   it for up to 20 images (`cosmic agent ask --image shot.png 'what is wrong here?'`). `--audio path` attaches
---   audio (WAV, MP3, M4A, Ogg or FLAC, up to 10 MiB) the same way for a Google or OpenRouter model that supports
---   audio. The other providers take no audio here.
--- - `chat` takes one prompt a line until `/exit`. A line typed at a terminal while the model works steers it.
---   `/later <prompt>` waits for the turn to end. `/auto` turns auto mode (`--auto`) on or off. `/model <name>`
---   switches to another model. `/clear` starts fresh in the same session: the model reads nothing from earlier
---   turns, while `show` still prints them. A failed turn does not end the chat. A line that names a PNG, JPEG, GIF
---   or WebP file attaches the image and waits for the turn to end. Drop a file on the terminal to insert its path
---   (`what is wrong in shot.png?`).
--- - `resume` finishes the turn that a run left unfinished.
--- - `rpc` runs one session for another program. It reads commands as JSON lines on standard input and writes events
---   on standard output. A failed turn does not end the session.
--- - `serve` gives the Claude Code of this computer, with its own sign-in, to other programs as files, until a signal
---   comes ([`cosmic.agent.claude_code.srv`]). The programs of a `cosmic machine` here have it at `/n/claude`.
---   `serve agent` gives them conversations with `cosmic agent` instead, at `/n/agent` ([`cosmic.agent.srv`]), with your
---   keys. They are sessions of sessions.db, so `show` and `chat --session` have them too. Those that `ask`, `chat`
---   and `rpc` start are not there. A model such as `opus` answers, or `claude/opus` while `serve` runs too. The sandbox options hold
---   the tools of a model such as `opus`, in the folder that the conversation names. They do not hold those of
---   `claude/opus`. MCP servers and GitHub are not there.
---   `--port 5640` also offers the service at that port to the other machines of the tailnet of this computer, for as
---   long as the command runs. In `cosmic sh` there, `mount tcp://NAME:5640 /n/claude` has the files. Everyone who can
---   connect, by the policy of the tailnet, then uses your account or your keys, and can have an agent read and change
---   files here. Claude Code can run programs here with your rights.
--- - While `chat` or `rpc` waits for a line, it sends the last request again every 4.5 minutes, asking for no reply,
---   for up to an hour (`--keep-warm`). The API then keeps the conversation in its cache: each such request costs
---   0.05x of the conversation's input price (0.1x with haiku), and the cache miss it saves costs 1.25x. rpc reports
---   each as a request event with `"warm": true`.
--- - `key [name]` keeps the API key of `anthropic`, `openai`, `gemini` or `openrouter`, used when the environment
---   sets none. The name of a host, such as `api.example.com`, keeps a key that the programs of `cosmic machine` can use
---   there ([`cosmic.factotum.srv`]). For `controlplane.tailscale.com` it is an auth key, with which this computer joins
---   your tailnet without a sign-in ([`cmd.cosmic.help.tailscale`]). It prompts for the key
---   without echoing it, or reads a line from standard input. At a terminal,
---   `key openrouter` also prints a sign-in page and accepts the code from that page instead of a key. The key goes
---   to `~/.config/cosmic/keys.db`, which you alone can read and the sandboxed tools cannot. A new key does not replace
---   the one that is there: `--clear` forgets that one first. With no name, it says which keys are set. `key github` signs in to GitHub using cosmic's GitHub App: enter the shown
---   code on GitHub's page and choose the App's repositories at the address it prints. `--app ID` signs in with your
---   own App using that client id. A run keeps its starting token.
---   GitHub expires that token after 1 to 8 hours unless the App's "Expire user authorization tokens" is off.
--- - `model [name]` sets the default model for new sessions, using any name `--model` takes. With no name, it lists
---   the models for providers with a key set, marking the default with `*`. `--clear` clears the choice in
---   `~/.config/cosmic/settings`.
--- - `sessions` lists the newest sessions in this directory.
--- - `show` prints a kept session as Markdown: the newest in this directory, or `--session`'s. `--full` prints every
---   line of it.
--- - `prompt` and `policy` show a run before it starts. `prompt` prints what the model reads before your prompt: the
---   system prompt (including the GitHub rule when a credential is set), the MCP servers and the run tool's text.
---   `policy` prints, path by path, the sandbox that tools run under here. `policy clear-home` empties the commands'
---   kept home.
---
--- Model and session:
---
--- - `--model` picks the model and its provider. Anthropic (`ANTHROPIC_API_KEY`) takes `opus`, `sonnet` or `haiku`
---   (the latest of each), or a full `claude-...` name. OpenAI (`OPENAI_API_KEY`, `cosmic docs cosmic.agent.openai`)
---   takes `astra`, `sol`, `terra` or `luna` (the latest of each), or a full `gpt-...` name. Google (`GEMINI_API_KEY`,
---   `cosmic docs cosmic.agent.gemini`) takes `carbon`, `neon`, `helium` or `lite`, or a full `gemini-...` name.
---   OpenRouter (`OPENROUTER_API_KEY`, `cosmic docs cosmic.agent.openrouter`) takes a maker and model
---   (`anthropic/claude-haiku-5.5`), any model that takes tools. `claude/opus`, `claude/sonnet` or `claude/haiku` is
---   that model of the Claude Code of this computer, with its own sign-in (`cosmic docs cosmic.agent.claude_code`).
--- - Without `--model`, an existing session keeps its own model. A fresh session uses what `cosmic agent model`
---   chose. If none is set, it uses the first provider with a key, in order: `opus` (Anthropic), `sol` (OpenAI),
---   `helium` (Google), or `anthropic/claude-sonnet-5.6` (OpenRouter). Unless only Anthropic's key is set, a line on
---   standard error says which model answers.
--- - `--provider anthropic|openai|gemini|openrouter|claude`, or `COSMIC_AGENT_PROVIDER`, sets the provider outright. A key
---   goes to its own provider alone.
--- - `--effort low|medium|high|xhigh|max` sets how hard the model thinks (default low for haiku, medium for the
---   rest).
--- - `--budget tokens=N,cost=USD,turns=N,time=N[s|m|h]` caps what each turn may spend, using any of the four limits.
---   Turns counts requests. The model reads the limits with the prompt. The first limit reached ends the turn for
---   good, and the agent says which one.
--- - `ask`, `chat` and `rpc` start a fresh session. `--continue` continues the newest session in the
---   directory, and `--session <id>` continues any session. `--fork` copies the newest session (or `--session`'s) and
---   continues in the copy. Each says so on standard error. `resume` takes the newest session, or `--session`'s.
--- - Under `cosmic machine`, a `chat` whose starter set `COSMIC_RESUME` writes how it goes on with its session to
---   `/prog/self/resume`, so that the starter can begin it again (`cosmic docs cosmic.proc.srv`).
--- - The model's one tool is run. Its snippets run no program unless `--commands` lets them (Host.bash).
---
--- Events and rpc commands:
---
--- `rpc` and `ask --json` print events. Each event is one JSON object on a line, printed once its data is saved:
---
--- - `{"type":"session","id":"k3x9a7bq"}` names the session. rpc adds `unfinished` and `model` (the model that answers the
---   next prompt).
--- - `message`: a message joined the conversation, in the form the API takes, with `at` (when it arrived) and the
---   `model` of a reply.
--- - `tool`: a call starts (`name`, `input`).
--- - `result`: a call ended (`name`, `is_error`).
--- - `request`: a request ended (its model, status, ms, tokens and cost).
--- - `end`: the turn ended (`ok`, and `error` when `ok` is false).
--- - `error`: a command was refused.
---
--- The rpc commands are:
---
--- - `{"type":"prompt","text":"..."}` runs a turn. `"attachments"` is a list of files (each as base64 bytes) that
---   adds images and sounds like `ask --image` and `--audio`, with the same limits. `follow_up` also takes
---   `"attachments"`, and `steer` does not. `"model":"haiku"` switches the model from this prompt on, and emits a
---   `model` event. If that model is unavailable, the turn ends without an answer.
--- - `steer` goes to the model after the running tool, and skips the calls after it.
--- - `follow_up` runs after the turn.
--- - `abort` stops the turn, a tool or a reply where it is. The words so far are kept as a message. The commands
---   that wait run next: to stop those too, send `abort` during each.
--- - `resume` finishes an unfinished turn.
--- - `clear` starts fresh after the turn. The model reads nothing said before it, though the history stays in the
---   session. A `clear` event says so.
---
--- Between turns, `steer` and `follow_up` run as prompts. A `steer` that comes too late for its turn runs before the
--- other commands that wait, but not before a `clear` that came first.
---
--- The sandbox (`cosmic docs cosmic.agent.policy`):
---
--- - Snippets can read and change the working directory. Their programs have a home of their own, which outlives each
---   command. They reach nothing else, not even the network.
--- - Without `--commands`, no program runs: the sandbox refuses execute permission on every file except cosmic's own.
---   With `--sandbox off`, a snippet can still run a program.
--- - `--modules` sets where snippets can load code from. `cosmic` is the standard library. A directory lets snippets
---   require modules under it as a file at its root does (`.` is the working directory; any other directory needs a
---   `--grant`). `NAME=MODULE`, as in `cosmic,.,Window=lib.window`, gives every snippet that module of the other items as
---   `Window` without a require. `--modules none` loads only Host, Fs, Shell (a snippet's file calls) and the MCP
---   servers' modules.
---   Snippets never have `load`, `loadfile` or `dofile`. The default is `cosmic,.`. This applies only to snippets; a
---   program run with `--commands` (including `cosmic -e`) loads whatever the sandbox allows.
--- - `--sandbox read` lets snippets and their programs change nothing.
--- - `--sandbox off` runs snippets and their programs with your user's rights and environment, including your API
---   key.
--- - Without `--network` or `--connect`, snippets and their programs reach no host. On Linux, they have their own
---   loopback (127.0.0.1), so a program can start a server and call it.
--- - `--network` lets snippets and their programs reach the network. Your SSL_CERT_FILE goes with it (and with
---   `--connect`), so a proxy that signs with its own root is trusted.
--- - `chat` on a terminal asks you about each refused host and port. Press `y` to allow it until the chat ends, or
---   `n` to keep refusing it. A hostname that resolves to a private address stays refused, except when your
---   `https_proxy` resolves it.
--- - `--connect host:port` opens one more target. A literal IP address, including loopback or private
---   (`--connect 127.0.0.1:8123`), is reached directly. A hostname reaches only public addresses, as with
---   `--network`. A port of `*` opens every port on the host. Behind an `https_proxy`, any address not in `no_proxy`
---   goes through the proxy, which reaches its own host's loopback.
--- - `--grant path[:rwxc]` adds a path. In a `chat` at a terminal, or with `--auto`, a snippet can ask for one
---   ([`Host.request_access`]).
--- - Snippets can change a repository in the working directory, including `.git`. A hook or setting they leave there
---   runs with your rights on your next git command. Check before you run git after a run you do not trust.
---
--- GitHub (`cosmic docs cosmic.agent.github`): snippets can push HEAD to a branch of the working directory's `origin`
--- with Host.git_push and open draft pull requests with Host.github_pr. To enable this, set `GITHUB_TOKEN` (a
--- fine-grained token with write access to Contents and Pull requests), set `GITHUB_APP_CLIENT_ID` and
--- `GITHUB_APP_KEY_FILE` (for a GitHub App), or sign in with `cosmic agent key github`. The agent's own process holds
--- the credential, so no snippet can read it unless `--sandbox off` is set or the key file is in a directory snippets
--- can read (such as the working directory). Keep it outside. Each branch starts with `COSMIC_AGENT_BRANCH_PREFIX`
--- (default `agent/`, ending with `/`), is never the origin's default branch, and is never force-pushed.
---
--- Output and sessions:
---
--- - The turn's answer goes to standard output. Standard error shows each tool call as Markdown (with run's code in a
---   teal fence), the first lines of what run printed, and what the model says along the way.
--- - Everything is saved in sessions.db, in `$XDG_DATA_HOME/cosmic/agent` (or `~/.local/share/cosmic/agent`), before
---   it is shown. This includes each message, each tool's full output, and each request with its usage and cost
---   (`cosmic docs cosmic.agent.sessions`). The model reads this history with Host.output and Host.history in run.
--- - `show` prints a session as Markdown. Your words are a block quote, the agent's are plain text (a quote of its
---   own is two levels deep), and tool activity is in `<details>` with long programs and outputs truncated. A
---   horizontal rule and timestamp appear at a new day and after an hour's pause. With `--follow`, `show` keeps
---   streaming as the session runs, for use in another terminal, an editor or a viewer:
---   `cosmic agent show --follow > talk.md`.
--- - A run that ends mid-turn loses nothing: `cosmic agent resume` takes the turn up again
---   (`cosmic docs cosmic.agent`).
--- - A program runs the loop itself with [`cosmic.agent`].
--- @public

local Flags = require("cosmic.flags")

local model: Flags.Option = { value = "name",
  about = "opus, sonnet, haiku or claude-...; astra, sol, terra, luna or gpt-... of OpenAI; " ..
    "carbon, neon, helium, lite or gemini-... of Google; vendor/name of OpenRouter; claude/opus of Claude Code " ..
    "(default the session's own, else what `cosmic agent model` chose, else one by the key that is set)" }
local provider: Flags.Option = { value = "name", about = "where the conversation goes (default COSMIC_AGENT_PROVIDER, else the " ..
    "model's, else the first whose key is set)",
  choices = { "anthropic", "openai", "gemini", "openrouter", "claude" } }
local effort: Flags.Option = { value = "level", about = "how hard it thinks (default low for haiku, medium for the rest, as cosmic.agent sets it)",
  choices = { "low", "medium", "high", "xhigh", "max" } }
local continue_: Flags.Option = { about = "go on with the newest session in this directory, not a fresh one" }
local new: Flags.Option = { moved = "a run starts a fresh session by itself, and --continue goes on with the newest one here" }
local fork: Flags.Option = { about = "copy the newest session here, or --session's, " ..
    "and go on in the copy" }
local session: Flags.Option = { value = "id", about = "continue the session with this id" }
local sandbox: Flags.Option = { value = "mode", about = "what the tools may change",
  choices = { "write", "read", "off" }, default = "write" }
local network: Flags.Option = { about = "let snippets (cosmic.http) and their programs reach the network" }
local connect: Flags.Option = { value = "host:port", about = "let the tools reach this target too: an address " ..
    "written out may be loopback or private (127.0.0.1:8123); a port of * opens every port" }
local auto: Flags.Option = { about = "auto mode: a small model judges each other host the tools want, against what you asked " ..
    "for; chat asks you where it is not sure, the rest refuse. It judges pushes, pull requests and MCP calls too" }
local grant: Flags.Option = { value = "path[:rwxc]",
  about = "let the tools reach this path too, read alone unless letters say more" }
local commands: Flags.Option = { about = "let snippets run programs (Host.bash), as the grants below let them; " ..
    "by default none runs" }
local modules: Flags.Option = { value = "list",
  about = "what snippets may load code from, by commas: cosmic (the standard library), a directory (its tree's " ..
    "modules, . the working directory's; --grant another), NAME=MODULE (one of these modules, which then needs no " ..
    "require), or none (default cosmic,.)" }
local budget: Flags.Option = { value = "limits",
  about = "the most each turn may spend, such as tokens=200000,cost=0.50,turns=20,time=10m; the first reached ends it" }
local mcp: Flags.Option = { value = "file",
  about = "the MCP servers snippets may call (default ~/.config/cosmic/mcp.json; see cosmic.agent.mcp)" }

local run_text: Flags.Option = { value = "file",
  about = "what the model reads of the run tool, in place of the text `cosmic agent prompt` shows" }

--- The options of a command that runs a session.
local function session_spec(): mut {string: Flags.Option}
  return {
    ["--model"] = model, ["--provider"] = provider, ["--effort"] = effort, ["--continue"] = continue_, ["--session"] = session,
    ["--new"] = new, ["--fork"] = fork,
    ["--sandbox"] = sandbox, ["--network"] = network, ["--connect"] = connect, ["--auto"] = auto, ["--grant"] = grant, ["--mcp"] = mcp,
    ["--commands"] = commands, ["--modules"] = modules, ["--budget"] = budget,
  }
end

--- The options of resume, which starts no session.
local function resume_spec(): {string: Flags.Option}
  local spec = session_spec()
  spec["--new"] = { moved = "resume goes on with a session; `cosmic agent ask` starts a fresh one" }
  return spec
end

--- The options of a session that waits for its next prompt: chat's and rpc's.
local function waiting_spec(): mut {string: Flags.Option}
  local spec = session_spec()
  spec["--keep-warm"] = { value = "minutes",
    about = "keep the conversation in the API's cache this long while idle (default 60; 0 for never)" }
  return spec
end

local ask_spec = session_spec()
ask_spec["--image"] = { value = "path", dash = "input", about = "send this image (PNG, JPEG, GIF or WebP, up to 32 MiB; a large one is made smaller) with the prompt; " ..
    "may be repeated, up to 20" }
ask_spec["--audio"] = { value = "path", dash = "input", about = "send this sound (WAV, MP3, M4A, Ogg or FLAC, up to 10 MiB) with the prompt, to a model that hears; " ..
    "needs --provider gemini or openrouter; may be repeated, up to 5" }
ask_spec["--run-text"] = run_text
ask_spec["--json"] = { about = "print each event as a line of JSON, not the model's words" }

local command: Flags.Command = {
  about = "run Claude, a coding agent, in a sandbox",
  usage = "ask [prompt...] | <chat|key|model|policy|prompt|resume|rpc|serve|sessions|show> ...",
  examples = {
    { line = "ask 'what does this repository do?'", about = "ask Claude about this directory" },
    { line = "chat", about = "start a conversation, one prompt per line" },
    { line = "model haiku", about = "ask Haiku from now on, in fresh sessions" },
    { line = "sessions", about = "list the kept sessions" },
    { line = "serve --port 5640", about = "offer the Claude Code of this computer to your other machines" },
    { line = "serve agent --port 5641", about = "offer conversations with the agent of this computer to them" },
    { line = "show --session k3x9a7bq", about = "print a kept session as Markdown" },
  },
  subcommands = {
    ask = { about = "run one prompt to the end from the given words, or standard input if none or `-`",
      usage = "[options] [prompt...]", spec = ask_spec },
    chat = { about = "start a conversation, one prompt per line, until /exit", spec = waiting_spec() },
    resume = { about = "finish the turn a run left unfinished", spec = resume_spec() },
    rpc = { about = "run one session for another program as JSON lines", spec = waiting_spec() },
    bridge = { moved = "`cosmic agent serve` and `cosmic machine --page 8100 --service claude` give the page of use.cosmic.as the Claude Code of this computer" },
    serve = { about = "give the Claude Code of this computer, or conversations with `cosmic agent`, to other programs as files, and with --port to your tailnet",
      usage = "[options] [claude|agent]", spec = { ["--port"] = { value = "port", integer = { min = 1, max = 65535 },
        about = "offer it at this port to the other machines of the tailnet too; who can connect uses your account or keys, and your files here" },
        ["--sandbox"] = sandbox, ["--network"] = network, ["--connect"] = connect, ["--grant"] = grant, ["--commands"] = commands } },
    sessions = { about = "list the newest sessions in this directory",
      spec = { ["--json"] = { about = "print a JSON object per session, one a line" } } },
    show = { about = "print a kept session as Markdown: the newest in this directory, or --session",
      spec = { ["--session"] = { value = "id", about = "show the session of this id" }, ["--full"] = { about = "show every line of each tool result and call input" },
        ["--follow"] = { about = "keep running and show each message as it arrives, until Ctrl-C" },
        ["--json"] = { about = "print each message as a line of JSON, as ask --json does, with nothing cut" } } },
    prompt = { about = "print what the model reads before a prompt: the system prompt, the MCP servers and the run tool's text",
      spec = { ["--commands"] = commands, ["--modules"] = modules, ["--mcp"] = mcp, ["--run-text"] = run_text } },
    policy = { about = "show the sandbox the tools would run under here; clear-home empties their kept home",
      usage = "[options] [clear-home]",
      spec = { ["--sandbox"] = sandbox, ["--network"] = network, ["--connect"] = connect, ["--grant"] = grant,
        ["--commands"] = commands } },
    key = { about = "keep the API key of a provider (anthropic, openai, gemini, openrouter) or a host, asked for and not shown, or sign in to github; with none, say which are set",
      usage = "[--clear] [--app id] [name]", spec = { ["--clear"] = { about = "forget the kept key" },
        ["--app"] = { value = "id", about = "sign in with this GitHub App client id instead of cosmic's" } } },
    model = { about = "choose the model for fresh sessions, using a name --model accepts; with none, list models that have a key",
      usage = "[--clear | --json | name]", spec = { ["--clear"] = { about = "forget the choice" },
        ["--json"] = { about = "print a JSON object per model, one a line" } } },
    outgoing = { about = "read the repository for a push; the agent starts it", hidden = true },
    worker = { about = "run the snippet worker process; the agent starts it", hidden = true,
      spec = { ["--modules"] = modules } },
  },
}

return command
