--- `cosmic agent ask [prompt...] | <chat|model|policy|prompt|resume|rpc|serve|sessions|show> ...`: a
--- small coding agent, after pi. It is Claude or another model, with one tool, run: it
--- checks and runs snippets in the cosmic environment, in a worker kept
--- for the session, which read, edit and write files, run programs where
--- `--commands` lets them, and query what the agent has kept. Every
--- snippet is held to a sandbox.
---
--- To start, go to the directory to work in and set the API key of a
--- provider: `ANTHROPIC_API_KEY` (Claude; for other credentials, see
--- `cosmic docs cosmic.agent.auth`), `OPENAI_API_KEY` (the GPT models,
--- Codex's too), `GEMINI_API_KEY` (Google's) or `OPENROUTER_API_KEY` (models of many makers). Or keep
--- one with `cosmic agent key`:
---
---     cosmic agent ask 'what does this repository do?'
---     cosmic agent chat                      a conversation, a prompt a line
---     cosmic agent sessions                  what was kept, newest first
---     cosmic agent ask --continue 'and now?' go on with the newest session here
---
--- Commands:
---
--- - `ask [prompt...]` runs one prompt to the end. The prompt is the
---   words, else all of standard input. A word `-` stands for standard
---   input (`cat log | cosmic agent ask 'why does this fail:' -`).
---   `--image path` sends an image (PNG, JPEG, GIF or WebP, up to 32 MiB)
---   with it, a large one made smaller first; repeat it for more, up to 20
---   (`cosmic agent ask --image shot.png 'what is wrong here?'`).
---   `--audio path` sends a sound (WAV, MP3, M4A, Ogg or FLAC, up to
---   10 MiB) the same way, to a model that hears it, of Google or OpenRouter: the other
---   providers take no audio here.
--- - `chat` takes one prompt a line until `/exit`. A line typed at a
---   terminal while the model works steers it. `/later <prompt>` waits
---   for the turn to end. `/auto` turns auto mode (`--auto`) on or
---   off. `/model <name>` goes on with another model. `/clear` begins anew
---   in the same session: the model reads nothing of what was said, and
---   `show` still tells it. A failed turn does not end the chat.
---   A line that names a PNG, JPEG, GIF or WebP file sends the picture with
---   it, and waits for the turn to end: drop the file on the terminal to
---   write its name (`what is wrong in shot.png?`).
--- - `resume` finishes the turn that a run left unfinished.
--- - `rpc` runs one session for another program. It reads commands as
---   JSON lines on standard input and writes events on standard output.
---   A failed turn does not end the session.
--- - While `chat` or `rpc` waits for a line, it sends the last request
---   again every 4.5 minutes, asking for no reply, for up to an hour
---   (`--keep-warm`). The API then keeps the conversation in its cache:
---   each such request costs 0.05x of the conversation's input price
---   (0.1x with haiku), and the cache miss it saves costs 1.25x. rpc tells
---   each as a request event, with `"warm": true`.
--- - `serve` runs one session, as `rpc` does, and shows it as a web page on
---   this machine (`--port`, default 8765). It prints a URL with a secret
---   token, which the page keeps for its own tab. The page sends prompts,
---   with images and sounds, steers and stops a turn. The server signs no
---   request, and runs no tool; the session behind it does, held to the
---   sandbox as every session is. Close the page and the session goes on;
---   open the URL again and the page shows what happened.
--- - `key [provider]` keeps the API key of `anthropic`, `openai`,
---   `gemini` or `openrouter`, for runs whose environment sets none. It asks for the
---   key and does not show it, or reads a line of standard input. At a
---   terminal `key openrouter` also names a page to sign in at, and takes
---   the code that page gives in place of a key. The key
---   goes to `~/.config/cosmic/agent-keys.json`, which you alone can read
---   and the sandboxed tools cannot. In a terminal of `cosmic desktop` the browser keeps it, and `--app` is refused. `--clear` forgets it. With no provider it says
---   which keys are set. `key github` signs in to GitHub, by the code of
---   cosmic's GitHub App: enter the code it shows on GitHub's page, and
---   choose the App's repositories at the address it names. `--app ID` signs
---   in by an App of yours with that client id, and later sign-ins go on
---   with it until `--clear`. A run keeps
---   the token that it begins with, which GitHub ends 1 to 8 hours later,
---   unless the App's "Expire user authorization tokens" is off.
--- - `model [name]` chooses the model of fresh sessions, by a name that
---   `--model` takes. With no name it lists the models of the providers
---   whose key is set, a `*` before the one that fresh sessions ask.
---   `--clear` forgets the choice, which is kept in
---   `~/.config/cosmic/settings`.
--- - `sessions` lists the newest sessions in this directory.
--- - `show` prints a kept session as Markdown: the newest in this
---   directory, or `--session`'s. `--full` prints every line of it.
--- - `prompt` and `policy` show a run before it starts. `prompt` prints
---   what the model reads before your prompt: the system prompt, with
---   the GitHub rule where a credential is set, the MCP servers and the
---   text of the run tool. `policy` prints, path by
---   path, the sandbox that the tools would run under here, and
---   `policy clear-home` empties the commands' kept home.
---
--- Model and session:
---
--- - `--model` picks the model, and with it the provider:
---   `opus`, `sonnet` or `haiku`, the latest of each, of Anthropic
---   (`ANTHROPIC_API_KEY`); `astra`, `sol`, `terra` or `luna`, the
---   latest of each, or a full `gpt-...` name, of OpenAI
---   (`OPENAI_API_KEY`, `cosmic docs cosmic.agent.openai`); `carbon`,
---   `neon`, `helium` or `lite`, or a full `gemini-...` name, of Google
---   (`GEMINI_API_KEY`, `cosmic docs cosmic.agent.gemini`); and a maker
---   and model (`anthropic/claude-haiku-5.5`), any that takes tools, of
---   OpenRouter (`OPENROUTER_API_KEY`, `cosmic docs
---   cosmic.agent.openrouter`).
--- - With no `--model`, a session goes on with its own model, and a fresh
---   one takes what `cosmic agent model` chose, else the first provider whose key is set: `opus` of Anthropic,
---   else `sol` of OpenAI, else `helium` of Google, else `anthropic/claude-sonnet-5.6` of
---   OpenRouter. Unless Anthropic's is the only key, a line on standard
---   error says which model answers.
--- - `--provider anthropic|openai|gemini|openrouter`, or `COSMIC_AGENT_PROVIDER`,
---   sets the provider outright. A key goes to its own provider alone.
--- - `--effort low|medium|high|xhigh|max` sets how hard it thinks
---   (default low for haiku, medium for the rest).
--- - `--budget tokens=N,cost=USD,turns=N,time=N[s|m|h]` caps what each
---   turn may spend, any of the four; turns counts requests. The model
---   reads the limits with the prompt. The first limit reached ends the
---   turn for good, and the agent says which.
--- - `ask`, `chat`, `rpc` and `serve` start a fresh session.
---   `--continue` goes on with the newest one in the directory,
---   `--session <id>` with any session, and `--fork` copies the newest
---   (or `--session`'s) and goes on in the copy. Each says so on
---   standard error. `resume` takes the newest, or `--session`'s.
--- - The model's one tool is run. Its snippets run no program unless
---   `--commands` lets them (Host.bash).
---
--- Events and rpc commands:
---
--- `rpc` and `ask --json` print events. Each event is one JSON object on
--- a line, printed once what it tells of is kept:
---
--- - `{"type":"session","id":7}` names the session. rpc adds
---   `unfinished` and `model`, which answers the next prompt.
--- - `message`: a message joined the conversation, in the form the API
---   takes, with `at`, when it came, and the `model` of a reply.
--- - `tool`: a call starts (`name`, `input`).
--- - `result`: a call ended (`name`, `is_error`).
--- - `request`: a request ended (its model, status, ms, tokens and cost).
--- - `end`: the turn ended (`ok`, and `error` when `ok` is false).
--- - `error`: a command was refused.
---
--- The rpc commands are:
---
--- - `{"type":"prompt","text":"..."}` runs a turn. `"attachments"`, a
---   list of files, each its bytes in base64, adds images and sounds, as
---   `ask --image` and `--audio` do, with their limits (and, sent to
---   `serve`, at most 23 MiB of files in one command). `follow_up`
---   takes them too, and `steer` takes none. `"model":"haiku"` has another
---   model answer from this prompt on, as a `model` event then says. Where
---   that model cannot be had, the turn ends without an answer.
--- - `steer` goes to the model after the running tool, and skips the
---   calls after it.
--- - `follow_up` runs after the turn.
--- - `abort` stops the turn, a tool or a reply where it is. The words so
---   far are kept, as a message.
--- - `resume` finishes an unfinished turn.
--- - `clear` begins anew after the turn: the model reads nothing of what
---   was said so far, which stays in the session. A `clear` event says so.
---
--- Between turns, `steer` and `follow_up` run as prompts.
---
--- The sandbox (`cosmic docs cosmic.agent.policy`):
---
--- - Snippets can read and change the working directory. Their programs
---   have a home of their own, which outlives each command. They reach
---   nothing else, not even the network.
--- - Without `--commands`, no program runs: the sandbox refuses every
---   file but cosmic's own the right to run. With `--sandbox off`, a
---   snippet may still run one.
--- - `--modules` says what snippets load code from: `cosmic`, the
---   standard library, and a directory, whose tree's modules they require
---   as a file at its root does (`.`, the working directory, by default;
---   another needs a `--grant`). `--modules none` loads no code but Host,
---   Fs and Shell (a snippet's file calls) and the MCP servers' modules. A snippet has no `load`, `loadfile`
---   or `dofile` in any case. The default is `cosmic,.`. This holds the
---   snippets' own code; a program `--commands` lets run (`cosmic -e`
---   too) loads what the sandbox lets it.
--- - `--sandbox read` lets them change nothing.
--- - `--sandbox off` runs them with your user's rights and environment,
---   your API key included.
--- - Without `--network` or `--connect`, they reach no host. On Linux they may use a loopback of their own
---   (127.0.0.1), so a program can start a server and call it.
--- - `--network` lets snippets and their programs reach the network. Your SSL_CERT_FILE goes with it (and with
---   `--connect`), so a proxy that signs with its own root is trusted.
--- - `chat` on a terminal asks you about each host and port they are
---   refused: `y` opens that one until the chat ends, and `n` refuses it
---   until then. A name that leads to a private address stays refused,
---   but for one that an `https_proxy` of yours resolves.
--- - `--connect host:port` lets them reach one more target. An address
---   written out, loopback or private too (`--connect 127.0.0.1:8123`),
---   is reached directly; a name reaches only public addresses, as
---   `--network` does. A port of `*` opens every port of the host.
---   Behind an `https_proxy`, an address `no_proxy` does not name is
---   asked of the proxy, which reaches its own host's loopback.
--- - `--grant path[:rwxc]` adds a path. In a `chat` at a terminal, or with
---   `--auto`, a snippet can ask for one ([`Host.request_access`]).
--- - A repository in the working directory is theirs to change, `.git`
---   too. A hook or a setting that they leave there runs with your rights
---   at your next git command: look before you run git after a run that
---   you do not trust.
---
--- GitHub (`cosmic docs cosmic.agent.github`): set `GITHUB_TOKEN` (a
--- fine-grained token with Contents and Pull requests to write), or
--- `GITHUB_APP_CLIENT_ID` and `GITHUB_APP_KEY_FILE` (a GitHub App's), or
--- sign in with `cosmic agent key github`, and
--- snippets push HEAD to a branch of the working directory's `origin`
--- with Host.git_push and open draft pull requests with Host.github_pr.
--- The agent's own process holds the credential: no snippet reads it,
--- unless `--sandbox off`, or the key file is in a folder snippets read
--- (the working directory): keep it outside. Each branch starts with
--- `COSMIC_AGENT_BRANCH_PREFIX` (`agent/`, ending with `/`), is not the
--- origin's default branch, and none is forced.
---
--- Output and sessions:
---
--- - The turn's answer goes to standard output. Each tool call, as
---   Markdown (run's code in a teal fence), the first lines of what run
---   printed, and what the model
---   says on the way, go to standard error.
--- - Everything is kept in sessions.db, in `$XDG_DATA_HOME/cosmic/agent`
---   (or `~/.local/share/cosmic/agent`), before it is shown: each
---   message, each tool's whole output, and each request with its usage
---   and cost (`cosmic docs cosmic.agent.sessions`). The model reads it
---   with Host.output and Host.history in run.
--- - `show` prints a session as Markdown: your words are a block quote,
---   the agent's are plain text (a quote of its own is two levels deep),
---   and what it did is in `<details>`, long programs and outputs cut.
---   A rule and the time stand at a new day and after an hour's pause.
---   With `--follow` it goes on as the session does, in another
---   terminal, an editor or a viewer: `cosmic agent show --follow > talk.md`.
--- - A run that ends mid-turn loses nothing: `cosmic agent resume` takes
---   the turn up again (`cosmic docs cosmic.agent`).
--- - A program runs the loop itself with [`cosmic.agent`].
--- @public

local Flags = require("cosmic.flags")

local model: Flags.Option = { value = "name",
  about = "opus, sonnet or haiku; astra, sol, terra, luna or gpt-... of OpenAI; " ..
    "carbon, neon, helium, lite or gemini-... of Google; vendor/name of OpenRouter " ..
    "(default the session's own, else what `cosmic agent model` chose, else one by the key that is set)" }
local provider: Flags.Option = { value = "name", about = "where the conversation goes (default COSMIC_AGENT_PROVIDER, else the " ..
    "model's, else the first whose key is set)",
  choices = { "anthropic", "openai", "gemini", "openrouter" } }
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
    "modules, . the working directory's; --grant another), or none (default cosmic,.)" }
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

--- The options of `serve`: a waiting session's, the port and the address it listens at.
local function serve_spec(): mut {string: Flags.Option}
  local spec = waiting_spec()
  spec["--port"] = { value = "port", integer = { min = 1, max = 65535 }, about = "the port of the page, at 127.0.0.1 (default 8765)" }
  spec["--bind"] = { value = "address", about = "listen at this numeric address, not 127.0.0.1: 0.0.0.0 in a container " ..
      "whose port is published to the host's loopback as the same number; the URL and the page's Host stay " ..
      "127.0.0.1 (see doc/guides/agent.md)" }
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
  usage = "ask [prompt...] | <chat|model|policy|prompt|resume|rpc|serve|sessions|show> ...",
  examples = {
    { line = "ask 'what does this repository do?'", about = "ask Claude about this directory" },
    { line = "chat", about = "start a conversation, one prompt per line" },
    { line = "model haiku", about = "ask Haiku from now on, in fresh sessions" },
    { line = "sessions", about = "list the kept sessions" },
    { line = "show --session 3", about = "print a kept session as Markdown" },
  },
  subcommands = {
    ask = { about = "run one prompt to the end from the given words, or standard input if none or `-`",
      usage = "[options] [prompt...]", spec = ask_spec },
    chat = { about = "start a conversation, one prompt per line, until /exit", spec = waiting_spec() },
    resume = { about = "finish the turn a run left unfinished", spec = resume_spec() },
    rpc = { about = "run one session for another program as JSON lines", spec = waiting_spec() },
    serve = { about = "serve one session as a web page on this machine", spec = serve_spec() },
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
    key = { about = "keep a provider's API key (anthropic, openai, gemini, openrouter), asked for and not shown, or sign in to github; with none, say which are set",
      usage = "[--clear] [--app id] [provider]", spec = { ["--clear"] = { about = "forget the kept key" },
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
