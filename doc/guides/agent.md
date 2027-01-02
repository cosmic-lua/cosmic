# cosmic agent

<!-- policy: profiles = { "cosmic" } -->

`cosmic agent` is a small coding agent. It is Claude, with one tool
that runs programs to read, edit and write the files of one directory,
held to a sandbox.
This guide shows how it works, from an API key to a fixed project.

What it gives you:

- **Checked programs in place of shell commands.** The one tool,
  `run`, takes a short program in the cosmic environment. The agent
  type-checks it before it runs it. A refused program runs nothing,
  and the refusal says how to fix it.
- **No shell by default.** A program reads, edits and writes files
  through `Host` and cosmic's modules. On Linux, under the sandbox, it
  runs no other program. [`Host.bash`] runs one only with `--commands`.
- **A sandbox the kernel holds.** The tools change only the working
  directory and a home of their own. They get no network, and none of
  your environment but `PATH`, `LANG`, `LC_ALL` and `TERM`, so not your
  API key.
- **Everything is kept.** Each session's messages, each tool's whole
  output and each request's cost go to a SQLite database. With
  `--continue`, a later prompt goes on with the same session.
- **Limits per turn.** `--budget` caps the cost, requests, time or
  tokens of one prompt.

The examples use `tidy`, a folder of five Markdown files that
document a file-sorting tool. Three of its links are broken, and one
table is not documented yet. Each transcript is the output of a real
run with `--model haiku`, which the commands below leave out. A line
`...` marks text cut from this guide.

## an API key

The agent calls the Claude API directly, so it needs a credential,
usually an Anthropic API key. A Claude.ai subscription alone does not
give API access.

1. Sign in at [console.anthropic.com](https://console.anthropic.com).
2. Add credits, and set a monthly spend limit. That limit is the hard
   cap on what any key can spend.
3. Under API keys, make a key. It starts with `sk-ant-`, and the console
   shows it once.
4. Keep it in a file of its own, and read it into your shell:

```text
mkdir -p ~/.config/anthropic && chmod 700 ~/.config/anthropic
# paste the key into ~/.config/anthropic/key, then:
chmod 600 ~/.config/anthropic/key
export ANTHROPIC_API_KEY="$(cat ~/.config/anthropic/key)"
```

You can also let the agent store the key. `cosmic keys add anthropic`
asks for the key without showing it. It keeps the key in
`~/.config/cosmic/keys.db`, which only you can read and the agent's
sandboxed tools cannot. `cosmic keys` lists which keys are set, and
`cosmic keys delete anthropic` deletes one. A new key does not
replace the one that is there, so delete that one first.
`cosmic keys add` also takes `openai`, `gemini` and `openrouter`,
`claude` for a subscription (below), and
the name of a host, such as `api.example.com`. The programs of
`cosmic machine` can use all of these keys without seeing them
([`cosmic.factotum.srv`]). A machine with a name (`--name`) has keys of its
own instead.

`cosmic keys add github` signs in to GitHub with a code, so the agent
can push branches and open pull requests as you where cosmic's GitHub
App is installed. The programs of `cosmic machine` can use this sign-in
too, by the name `key:api.github.com`. Pass `--app ID` to use an App of yours instead, by its
client id, with device flow on.

A key in the environment comes first. With no key, the agent stops
before it sends anything, and exits 5:

```text
$ cosmic agent ask 'hi'
cosmic: agent: ask: no credential: set ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN, or federation's variables (cosmic docs cosmic.agent.auth); or OPENAI_API_KEY, GEMINI_API_KEY or OPENROUTER_API_KEY; or keep a key with cosmic keys add
```

`cosmic docs cosmic.agent.auth` lists the other ways to sign in: an
OAuth token, or Workload Identity Federation for CI with no stored key.

To use OpenAI instead, the models of Codex among them, make a key at
https://platform.openai.com/api-keys and export it as `OPENAI_API_KEY`.
A ChatGPT plan pays for no API use. `--model` is `astra`, `sol` (the
default there), `terra` or `luna`, the latest of each, or a full name:

```text
export OPENAI_API_KEY="$(cat ~/.config/openai/key)"
cosmic agent ask --model luna 'hi'
```

To use Google's Gemini models, make a key at
https://aistudio.google.com/apikey and export it as `GEMINI_API_KEY`.
`--model` is `carbon`, `neon`, `helium` (the default there) or `lite`, or
a full name:

```text
export GEMINI_API_KEY="$(cat ~/.config/gemini/key)"
cosmic agent ask --model lite 'hi'
```

To use OpenRouter, make a key at https://openrouter.ai/keys,
export it as `OPENROUTER_API_KEY`, and name a model with its maker and name:

```text
export OPENROUTER_API_KEY="$(cat ~/.config/openrouter/key)"
cosmic agent ask --model anthropic/claude-haiku-5.5 'hi'
```

To use the Claude Code of this computer, with the account that it is
signed in to and no key, write `claude/` before the name of the model:

```text
cosmic agent ask --model claude/opus 'hi'
```

Claude Code can also get the sign-in from `cosmic keys`, beside your other
keys. Run `claude setup-token`, which needs a subscription, and give the
token that it prints to this command:

```text
cosmic keys add claude
```

The token lasts a year. Claude Code then uses it and not its own
sign-in, and is not told it: `cosmic agent` puts it into the requests.

Claude Code answers, and `cosmic agent` still runs the tools and keeps
the session. The session itself then runs without a sandbox, because
Claude Code needs its own files; the tools keep theirs.

To have the same conversations with agents on all your machines, let one
computer serve them, with the keys and the Claude Code that are there:

```text
cosmic serve agent --hostname agent
```

This joins your tailnet as a machine of its own, named `agent`, and
prints where you sign it in the first time. The computer that serves
needs no Tailscale. Each machine of the tailnet has the conversations by
the same line. To serve them from another computer later, move the
node's folder `~/.local/share/cosmic/tailnet/agent` there, or the new
node gets another name. Mount them, and start one that works in a folder
of the computer that serves:

```text
mount tcp://agent:564 /mnt/agent
cd /mnt/agent
{ read id; echo model opus >&0; echo tools own >&0; echo dir /home/ann/src >&0; } <> clone
echo 'What is in this folder?' > $id/cons
cat $id/cons
```

Each conversation is a session of the computer that serves, where
`cosmic agent show` prints it and `cosmic agent chat --session`
continues it. Sessions that the command line started are not there. The
tools have the sandbox of `cosmic agent ask`, and the command takes its
options, such as `--commands`. Each caller chooses the folder.

Everyone who can connect, by the policy of the tailnet, uses your keys
and your Claude account, and can let Claude Code run programs on your
computer with your rights.

With `tools own machine`, the agent can also use the computer that you
are at. A program there gives it the tools, such as the window that shows
the conversation ([`cosmic.agent.loop`]).

`model claude/opus` has the Claude Code of the computer that serves
answer, with its own tools. It uses what `ANTHROPIC_API_KEY` or
`ANTHROPIC_AUTH_TOKEN` has in the environment of `cosmic serve agent`.
Without these, it uses the token of `cosmic keys add claude`, and then
its own sign-in. It does not use the key of `cosmic keys add anthropic`. With that token,
its tools can use each key that `cosmic keys` keeps, by its name
(`key:api.github.com`), as the programs of `cosmic machine` can. The sandbox does not hold that
one. When it asks before a call, `confirm` has the question. MCP
servers and GitHub are not there.

A computer without a tailnet can offer its conversations over ssh. Run
`cosmic serve agent` there, here on `devbox`, and forward the socket:

```text
ssh -N -o StreamLocalBindUnlink=yes \
  -L ~/.local/state/cosmic/srv/devbox.sock:/home/ann/.local/state/cosmic/srv/agent.sock devbox
```

In `cosmic sh`, `mount ~/.local/state/cosmic/srv/devbox.sock /n/devbox`
then has them.

The model's name selects the provider: any other name with a slash uses
OpenRouter. `--provider anthropic|openai|gemini|openrouter|claude` or
`COSMIC_AGENT_PROVIDER` sets the provider directly. If you name no
model, the agent uses the first of Anthropic, OpenAI, Google and
OpenRouter that has a key set, and prints a line saying which. Each key
goes to its own provider alone.

To use another model from now on, pass any name that `--model` takes to
`cosmic agent model`. With no name, `cosmic agent model` lists the
models that have a key and marks the one that a fresh session uses:

```text
$ cosmic agent model haiku
New sessions use claude-haiku-5-5, by anthropic. Existing sessions keep their own model until --model or /model sets another.
$ cosmic agent model
  opus  claude-opus-5-6  anthropic
  sonnet  claude-sonnet-5-6  anthropic
* haiku  claude-haiku-5-5  anthropic
```

`cosmic agent model --clear` forgets the choice. In a `chat`,
`/model sonnet` switches to another model from the next prompt on, and
`/model` shows which model is active. `/clear` starts over: the model
reads nothing of what was said so far, while `cosmic agent show` still
prints it.

An OpenRouter model must support tools.
`cosmic docs cosmic.agent.openrouter` lists what differs: the cache is
not kept warm, and the cost is the one OpenRouter reports.

To show the model a picture, pass `--image` to `ask` (PNG, JPEG, GIF or
WebP, up to 32 MiB; repeat it for more). The agent resizes large images
so no side is over 2576 pixels, the most that Claude reads:

```sh
cosmic agent ask --image shot.png 'what is wrong with this page?'
```

On OpenRouter the model must take images; where it does not, the error
says so. A program passes images in `attachments` to `agent:prompt` (see
`cosmic docs cosmic.agent.attachment`).

To let the model hear a sound, pass `--audio` (WAV, MP3, M4A, Ogg
or FLAC, up to 10 MiB; repeat it for up to 5) with a model that takes
audio. The file is sent as it is, and some models refuse a format, most
often FLAC:

```sh
cosmic agent ask --model google/gemini-2.5-flash --audio memo.m4a 'what is said?'
```

The Claude API takes no audio, so with a Claude model the command
refuses audio before it sends anything. A program passes audio in
`attachments` to `agent:prompt` (see
`cosmic docs cosmic.agent.attachment`).

## a first question

Go to the directory to work in, and ask:

```sh
cosmic agent ask 'what does this repository do? keep it short'
```

> ```teal
> for _, p in ipairs(Shell.find(".")!) do
>   print(p)
> end
> local ok, text = pcall(function() return Fs.read("README.md")! end)
> if ok then
>   print("--- README ---")
>   print(text:sub(1, 2000))
> else
>   print("no README.md")
> end
> ```
> ```error
> The checker refused the snippet, so it did not run:
> run.tl:2:35: this function returns nothing, and this returns 1 value (return_unexpected): declare the return list aft...
> run.tl: 1 error of return_unexpected in its bodies on line 2; follow the fix above
> run.tl:3:43: `text` is untrusted data (`any`), so it has no method `sub` to call (any_use): validate it with a [`cosm...
> run.tl: 1 error of any_use in its bodies on line 3; follow the fix above
> ```
> ```teal
> for _, p in ipairs(Shell.find(".")!) do
>   print(p)
> end
> local text = Fs.read("README.md")
> if text ~= nil then
>   print("--- README ---")
>   print(text:sub(1, 2000))
> else
>   print("no README.md")
> end
> ```
> ```output
> .git/COMMIT_EDITMSG
> .git/HEAD
> .git/config
> .git/description
> .git/hooks/applypatch-msg.sample
> .git/hooks/commit-msg.sample
> ... 46 more lines
> ```
> tidy is a tool that sorts the files in a folder into subfolders by file type. Its file types come from the IANA media types list. It is MIT licensed, and its docs are in `docs/`.

The output is Markdown, so a Markdown viewer shows it as above. Each
tool call goes to standard error, in a code fence:

- `teal`: a `run` program, laid out as `cosmic fix` lays out a file. The
  fence names the language, so a viewer colors it.
- `console`: a `bash` command of an older session, behind `$ `.
- `output`: the first 6 lines of what `run` printed.
- `error`: the first 12 lines of output from a failed call.
- `diff`: each [`Host.edit`] a `run` program made, after its output and
  a line `edit <path>` (an older session's `edit` calls show the same
  way). `@@` starts each replacement, `-` marks removed lines, `+` marks
  added lines, and a leading space marks unchanged context.

Each [`Host.write`] a program makes shows one line after its output,
outside any fence, such as `write notes.md (12 lines)`. The view keeps
about 64 KB of a program's changes, without lines that both sides share.
A line `... N more changes not shown` counts the rest.

The `teal`, `console` and `diff` fences show at most 12 lines. A line
`... N more lines` says how many more there are. An older session's
`read` and `write` show one line, such as `read README.md`. A fence is
longer than any run of backticks inside it, so no line closes it early.
The output strips all control characters except tab and newline, along
with characters that reverse text direction. Nothing can move the
cursor, send escape sequences to your terminal or reorder text on
screen. Line and column numbers in an error refer to the program as the
model wrote it, not as shown.

The answer goes to standard output, so
`cosmic agent ask '...' > answer.md` keeps only the answer. What a call
prints goes to standard error, so any secret that a call reads appears
there too.

## a change

Each `ask` starts a fresh session. `--continue` resumes the newest
session in the directory, so the model keeps what it found. The command
notes the resumed session on standard error.

```sh
cosmic agent ask --continue 'fix the broken links. for the #undo link, add a short Undo section to usage.md that says what the FAQ already says.'
```

> cosmic: agent: continuing session k3x9a7bq (6 messages, claude-haiku-5-5)
> ```teal
> for _, h in ipairs(Shell.grep("%]%(", { "README.md", "docs/install.md", "docs/usage.md", "docs/configuration.md", "do...
>   print(h.path .. ":" .. tostring(h.line) .. ": " .. h.text)
> end
> print("--- faq ---")
> print(Fs.read("docs/faq.md")!)
> print("--- usage ---")
> print(Fs.read("docs/usage.md")!)
> ```
> ```output
> --- faq ---
> # FAQ
>
> ## Does tidy delete files?
>
> No. It only moves them. Undo with `tidy --undo`, see [Usage](usage.md#undo).
> ... 17 more lines
> ```
> ```teal
> Host.edit("README.md", { { old = "(docs/config.md)", new = "(docs/configuration.md)" } })
> Host.edit("docs/faq.md", { { old = "(instal.md)", new = "(install.md)" } })
> Host.edit("docs/usage.md", { { old = "See the [FAQ](faq.md).\n", new = "See the [FAQ](faq.md).\n\n## Undo\n\nUndo the...
> print(Host.git_diff())
> ```
> ```output
> diff --git a/README.md b/README.md
> index eb4d218..bb463eb 100644
> --- a/README.md
> +++ b/README.md
> @@ -4,7 +4,7 @@
>
> ... 30 more lines
> ```
> edit README.md
> ```diff
> @@
> -(docs/config.md)
> +(docs/configuration.md)
> ```
> edit docs/faq.md
> ```diff
> @@
> -(instal.md)
> +(install.md)
> ```
> edit docs/usage.md
> ```diff
> @@
> +
> +## Undo
> +
> +Undo the last run with `tidy --undo`. tidy only moves files, so nothing is deleted.
> ```
> Fixed three things:
>
> - **README.md:** the Configuration link pointed to `docs/config.md`; it now points to `docs/configuration.md`.
> - **docs/faq.md:** the Install link pointed to `instal.md`; it now points to `install.md`.
> - **docs/usage.md:** added an `## Undo` section so the `#undo` anchor resolves. It says to run `tidy --undo` and that tidy only moves files, so nothing is deleted.
>
> I did not check the links by running anything; the edits are visible in `git diff`.

To check the work, ask again, or look with your own tools
(`git diff`). A program the checker refuses runs nothing, and the
refusal goes back to the model as an error:

```sh
cosmic agent ask --continue 'now check every relative link in every .md file, including #anchors, and list any that are still broken'
```

> cosmic: agent: continuing session k3x9a7bq (12 messages, claude-haiku-5-5)
> ```teal
> local function slug(h: string): string
>   local s = h:lower():gsub("[^%w%s%-_]", ""):gsub("%s", "-")
>   return s
> end
> local function anchors(path: string): {string}
>   local out: mut {string} = {}
>   local text = Fs.read(path)
>   if text == nil then return out end
>   for line in text:gmatch("[^\n]+") do
>     local h = line:match("^#+%s+(.-)%s*$")
>     if h ~= nil then out[#out + 1] = slug(h) end
>   end
> ... 37 more lines
> ```
> ```error
> The checker refused the snippet, so it did not run. It made these rewrites, which keep what it meant; write them so i...
> run.tl:24:20: and_ternary: `file == "" and path or (dir .. "/" .. file)` -> `if file == "" then path else (dir .. "/"...
> run.tl:24:64: nil_not_allowed: `file` -> `file!`
> The errors left, with columns of the rewritten lines:
> run.tl:27:14: `frag ~= ""` is a boolean and `full:match("%.md$")` is `string?`: `and` answers the left operand when i...
> run.tl: 1 error of or_mix in its bodies on line 27; follow the fix above
> ```
> ```teal
> ...
> ```
> ```output
> checked 13 links
> no broken links
> ```
> No broken links remain. I checked 13 relative links across the `.md` files, including the `#undo` anchor in `docs/usage.md`. External links (`http:`, `mailto:` and similar) were skipped.

## the tools

The agent gives the model one tool, `run`: a program in the cosmic
environment, running in a worker kept for the session. One program does
the work of many tool calls and prints only what the model needs. The
agent type-checks it first: a refusal runs nothing and names the fix.

A `run` program reads the directory with the standard library, using `!`
on each call so failures raise. It changes the directory through
[`Host`], whose calls match the commands they are named for, return
values instead of text, and raise when they fail:

- `Shell.find(dir, suffix?)!`: every file under `dir`, sorted.
- `Fs.read(path)!` and `Shell.lines(path, first?, last?)!`: a file's
  text, or a range of its lines.
- `Shell.grep(pattern, paths, options?)!`: the lines that hold a pattern
  (a Lua pattern, plain text or a regex, by `syntax`), each as
  `{path, line, text, before, after}`, with `context` lines around it.
- [`Host.source`] (`names, paths?`): the source of a function, a type or
  a file's own variable by its name, with its comment and its lines,
  from the project's `.tl` files.
- [`Host.edit`] (exact replacements, `{ { old = "...", new = "..." } }`,
  each old text in the file once) and [`Host.write`].
- [`Http.fetch`] (`url, opts?`): an HTTP request to a public address
  with `--network`, or to a `--connect` target. It follows no redirect.
- [`Host.git_status`], [`Host.git_diff`], [`Host.git_log`],
  [`Host.git_add`] and [`Host.git_commit`]: the repository, read and
  committed with no git program and no hook.
- [`Host.check`]: checks a file the program wrote, by its type, and lays
  out a Teal file that passes, as `cosmic fix` does. [`Host.test`] runs
  a cosmic project's tests.
- [`Host.uses`], [`Host.rename`] and [`Host.unused`]: where a cosmic
  project's names are used, a name changed everywhere, and the functions
  that nothing uses.
- [`Host.reply`]: the turn's whole answer, with values the program
  found.
- [`Host.show`]: a picture that the model sees with the output, from a
  file or from an MCP tool.
- `Host.output(id)` and `Host.history(query)`: what the sessions
  database keeps (see "sessions" below).
- [`Host.modules()`] lists the `cosmic.*` modules a program may require.
  `Host.docs(name)` shows a module (one line per function, or names
  alone in the largest modules) or a single function in full.
  `Host.docs("walk")` searches across all modules and lists one line for
  each matching function.

`--commands` adds one call:

- `Host.bash(command)`: a shell command in the directory, under the same
  sandbox, as `{output, ok, code}`.

`cosmic agent prompt` prints what the model reads before your prompt:
the system prompt, the MCP servers and the text of `run` (not the JSON
schema of its input). It takes `--commands`, `--modules` and `--mcp`, as
a session does.

Without `--commands`, the model uses `Host` and cosmic's modules to do
its work. That covers most tasks in a repository. To write a commit
message, it reads the change with [`Host.git_diff`], and to commit it
calls [`Host.git_add`] and [`Host.git_commit`]. With `--commands`, the
model runs your programs too (`make`, the project's own tests), so the
sandbox is its only fence.

### MCP servers

A program may call the tools of MCP servers that you name. The list is
`~/.config/cosmic/mcp.json` (`$XDG_CONFIG_HOME/cosmic/mcp.json`), or the
file that `--mcp` gives:

```text
{"servers": {
  "notes": {"command": ["/usr/local/bin/notes-mcp"],
            "description": "the team's notes"},
  "docs":  {"url": "https://docs.example.com/mcp"},
  "player": {"socket": "/run/user/1000/player.sock"}
}}
```

A program calls the server `notes` with `require("mcp.notes")`.

- **`command`**: runs in its own sandbox, which reaches only what a
  `policy` beside the command grants. It starts in `/`, so write each
  path in its command and policy as an absolute path. The agent refuses
  to run a server binary inside a directory that the agent's tools can
  write. Do not pass a script or package from such a directory as an
  argument either, because the agent does not check arguments.
- **`url`**: sends requests with no credentials. The config takes no
  token and no OAuth sign-in, so a server that requires authentication
  refuses the call with HTTP 401.
- **`socket`**: connects to a program that is already running, so the
  server can expose what that program shows and does while you use it. A
  session with a `socket` server runs the agent itself without a sandbox
  and says so, while the agent's tools keep their sandbox.

`cosmic docs cosmic.agent.mcp` has the whole form.

## the sandbox

`cosmic agent policy` prints what the tools may reach here, path by
path, with the same flags, before you run anything. Here, paths in
your home are shown as `~`:

```text
$ cosmic agent policy
programs: none without --commands: the sandbox allows only cosmic to run, regardless of x grants below
home: ~/.cache/cosmic/agent/home, kept between sessions, 0.0 KB (cosmic agent policy clear-home empties it)
network: none but a loopback of the command's own
grants (r reads, w writes, x runs, c creates and removes):
  rx    /bin
  rw    /dev/null
  r     /etc/ssl
  ...
  rwxc  ~/.cache/cosmic/agent/home
  rwxc  ~/src/tidy
  rx    /usr
  ...
tmp: a fresh /tmp for each command, removed after it; with --commands, TMPDIR is a fresh directory in the home, where programs run
...
processes: at most 512
open files: at most 4096 in each process
env passed on: LANG LC_ALL TERM
...
```

What the default sandbox holds:

- **Files.** The tools read, write and create in the working directory
  and in their home. They read and run the system's programs (`/usr`,
  `/bin`, the directories on `PATH`), and read the files programs need,
  such as `/etc/ssl`. Nothing else is there.
- **Git.** A repository in the working directory is the commands' to
  change, its `.git` too, as are the git directories of a worktree or a
  submodule. If a worktree's repository is not named `.git`, `name.git`
  or `.bare`, the agent notes it at startup, and `--grant` adds it. So
  `git commit` works by [`Host.bash`], and [`Host.git_add`] and
  [`Host.git_commit`] work without `--commands`. A command may also
  leave a hook, or a setting such as `core.fsmonitor`. Your next git
  command there runs it outside the sandbox, with your rights. After a
  run you do not trust, look at `.git/hooks` and `.git/config` first, or
  use `--sandbox read`.
- **Programs.** Without `--commands`, only cosmic's own binaries can
  run. With `--sandbox off`, a `run` program can still run other
  programs.
- **Home.** The commands get a home of their own, not yours, kept from
  one session to the next. Every session shares it, so keep nothing
  secret in it. `cosmic agent policy clear-home` empties it.
- **Temporary files.** With `--commands`, `TMPDIR` is a fresh directory
  in that home, so a test can run a program it writes there. The agent
  removes it when the session ends, when a program times out or when you
  stop a turn. No program runs from `/tmp`.
- **Environment.** A command gets `PATH`, `LANG`, `LC_ALL` and `TERM`
  from yours, and its own `HOME`, `TMPDIR` and the like. No other
  variable of yours is passed, so no key of yours reaches it. A command
  cannot read the arguments or environment of your other processes, nor
  list them, so `ps`, `pgrep` and `top` fail on macOS, even for its own
  children. The agent also moves its keys and tokens out of its own
  environment as it starts.
- **Network.** The tools have no network access. On Linux, a command
  gets its own loopback interface so it can start and test a server. The
  host's services are not on that loopback.

The kernel enforces the sandbox. On Linux, a command runs in its own
root filesystem (containing only granted paths) and its own PID
namespace. On macOS, it runs under Seatbelt. A `run` program runs in a
worker with the same grants. [`cosmic.agent.policy`] holds the details.

These flags change it:

- `--sandbox read`: the tools change nothing. Use it for advice.
- `--network`: the tools may reach public addresses. `SSL_CERT_FILE`
  goes with it, so a proxy that signs with its own root is trusted.
- `--connect host:port`: one more target. An address written out may be
  loopback or private (`--connect 127.0.0.1:8123`).
- `--auto`: enables auto mode. A small model, the judge, decides whether
  the tools may connect to a host that no flag names. The judge reads
  what you wrote, what the agent told you right before, and the code
  that asks, but never tool output. For a path request, it also reads
  the agent's working directory. What you pipe into `ask` counts as your
  words. The judge leaves to you any email address or account that you
  did not write or agree to when the agent asked. A yes holds for that
  host during the calls of that reply, and a no gives the model a
  reason. After 3 refusals in a row, or 20 in total, the judge is not
  asked again until you write. If the judge is unsure, `chat` asks you
  and the other commands refuse. Because the judge is a model, it can be
  wrong: a snippet it approves, or a program left running by an earlier
  snippet, can send that host anything the tools can read. The judge's
  own requests do not count toward `--budget`. [`cosmic.agent.judge`]
  holds the details.

  The judge also checks three other actions before they run: a push, a
  pull request, and a call to an MCP tool unless the server marks it as
  read-only (`readOnlyHint`) and not open-world (`openWorldHint` false).
  Without `--auto`, these actions run without asking. A yes covers one
  action, once. For a push, the judge reads the commit messages and file
  names, not file contents, and it cannot judge a push that adds more
  than 50 commits. Commits that origin holds only under refs this clone
  never fetched count toward that limit, so run `git fetch` first when
  others have pushed. If the judge is unsure, `chat` at a terminal asks
  you. Elsewhere, the model is told to end its turn and ask you, and the
  judge reads your answer together with the model's question. In `chat`
  at a terminal, `/auto` turns auto mode on or off (`/auto on`,
  `/auto off`).
- `--grant path[:rwxc]`: grants access to one more path, read-only
  unless the letters grant more. A snippet can also request a path
  during a session with `Host.request_access(path, "r")`: `chat` at a
  terminal asks you, and `--auto` asks the judge. Opening a directory
  opens everything inside it, including hidden files. The judge decides
  alone only for read or execute access to a path in your home with no
  hidden name in the path itself. It leaves all other paths, and any
  write access, to you. After a yes, the session restarts with the path
  open and continues the same turn: programs left running by a snippet
  end, MCP servers restart, and `--budget` resets. One run opens at most
  16 paths. After a no, the same request is not asked again until you
  write, and after three refusals no request is asked until you write.
  The path closes when the run ends. The session must run in its own
  sandbox, so this does not work on macOS yet. It also does not work in
  a `chat` whose input is not a terminal.
- `--sandbox off`: disables the sandbox. The tools get your user's
  rights and environment, including any keys set in it, and can read the
  stored keys file.

With no network, a fetch fails, and the model says so:

```sh
cosmic agent ask 'do the external (http) links in the docs still work?'
```

> ...
> ```teal
> local url = "https://www.iana.org/assignments/media-types/media-types.xhtml"
> local res, err = Http.fetch(url, { fail_status = false })
> if res ~= nil then
>   print(tostring(res.status))
> else
>   print("failed: " .. tostring(err))
> end
> ```
> ```output
> failed: http: cannot connect: www.iana.org:443: www.iana.org: Connection refused
> ```
> I couldn't check the links from here. The only external link in the docs is in `README.md:12`, to `https://www.iana.org/assignments/media-types/media-types.xhtml`. My request to it failed with "Connection refused" on port 443, so this sandbox appears to have no outbound network access. That means I can't say whether the link works.
>
> The other docs (`docs/*.md`) contain no http links. The only other match was in `.git/hooks/fsmonitor-watchman.sample`, which is a sample hook file, not documentation.
>
> If you want the link checked, run the check from a machine with network access.

With `--continue --network`, the same session goes on:

```sh
cosmic agent ask --continue --network 'ok, try again'
```

> cosmic: agent: continuing session m07qd4xe (10 messages, claude-haiku-5-5)
> ```teal
> local url = "https://www.iana.org/assignments/media-types/media-types.xhtml"
> local res, err = Http.fetch(url, { fail_status = false })
> if res ~= nil then
>   print(tostring(res.status))
> else
>   print("failed: " .. tostring(err))
> end
> ```
> ```output
> 302
> ```
> The IANA link now responds with HTTP 302, a redirect, so the link works. The fetch doesn't follow redirects, so I didn't check the final page. The redirect target is the only thing left unverified.

## budgets

`--budget` caps what one turn may spend. A turn is all the work for one
prompt. `--budget` takes any of `cost=USD`, `turns=N`, `time=N[s|m|h]`
and `tokens=N`. `turns` counts requests to the API, not prompts. The
model reads the limits with the prompt, and the first limit reached ends
the turn:

```sh
cosmic agent ask --budget turns=2 'document the [ignore] table in docs/configuration.md: it lists file names tidy never moves. keep it short.'
```

> ```teal
> local doc = Fs.read("docs/configuration.md")!
> print(doc)
> print("-----")
> for _, h in ipairs(Shell.grep("ignore", Shell.find("src", ".tl")!, { syntax = "plain", context = 3 })!) do
>   print(h.path .. ":" .. tostring(h.line) .. ": " .. h.text)
>   for _, b in ipairs(h.before) do
>     print("  < " .. b)
>   end
>   for _, a in ipairs(h.after) do
>     print("  > " .. a)
>   end
> end
> ```
> ```error
> # Configuration
>
> tidy reads `~/.config/tidy/rules.toml` if it is there.
>
>     [images]
>     folder = "pictures"
>
> The [ignore] table is not documented yet.
>
> Back to [Usage](usage.md) or the [README](../README.md).
>
> -----
> ... 1 more line
> ```
> cosmic: agent: ask: the turn's budget is spent: 2 requests, of 2; continue with `cosmic agent ask --session b4t1zk8w 'go on'` and a larger --budget

A summary of the conversation can reach the limit. One more request then
runs so its reply keeps the summary. If the summary or that request
fails, the turn ends at once.

A turn that reaches its budget exits 1. To go on, send a prompt with a
larger budget:

```sh
cosmic agent ask --continue --budget turns=6 'go on'
```

> cosmic: agent: continuing session b4t1zk8w (5 messages, claude-haiku-5-5)
> ...
> ```teal
> local all = Shell.find(".")!
> print(#all .. " files")
> for _, p in ipairs(all) do
>   print(p)
> end
> for _, h in ipairs(Shell.grep("ignore", all, { syntax = "plain", context = 2 })!) do
>   print(h.path .. ":" .. tostring(h.line) .. ": " .. h.text)
>   for _, b in ipairs(h.before) do
>     print("  < " .. b)
>   end
>   for _, a in ipairs(h.after) do
>     print("  > " .. a)
> ... 3 more lines
> ```
> ```output
> [The snippet ran once, with these rewrites, which keep what it meant; what it did is done, so do not run it again:
> run.tl:2:7: concat_type: `#all` -> `tostring(#all)`]
> 38 files
> .git/COMMIT_EDITMSG
> .git/HEAD
> .git/config
> ... 55 more lines
> ```
> edit docs/configuration.md
> ...
> I added an [ignore] section to docs/configuration.md, in place of the line that said it was not documented yet. It reads: "## [ignore]" then "The `[ignore]` table lists file names tidy never moves." This directory holds only docs and no tidy source, so I could not check the key format or how tidy reads the table. The section gives no key syntax for that reason.

`--model sonnet` costs less than the default, `opus`. `--model haiku`
costs least: its input and output cost a twentieth of sonnet's, or a
quarter for a prompt over 100,000 tokens. A session keeps the model it
used last until `--model`, or `/model` in a `chat`, names another.
`--effort low` to `max` sets how hard the model thinks. The default is
`low` for haiku and `medium` for the rest (at `medium`, haiku costs a
quarter more on the same evals and passes no more).

## sessions

cosmic stores each session in `sessions.db` under
`$XDG_DATA_HOME/cosmic/agent` (by default
`~/.local/share/cosmic/agent`). The database records each message, each
tool's whole output, and each request with its tokens and cost, writing
each entry before showing it. `cosmic agent sessions` lists the 20
newest sessions in the working directory. A later recording of the
`tidy` prompts left these, so its counts differ:

```text
id        started              model              msgs  context     cost  first prompt
m07qd4xe  2026-12-23 05:47:57  claude-haiku-5-5     10     8.1k   $0.002  do the external (http) links in the docs still work?
b4t1zk8w  2026-12-23 05:47:49  claude-haiku-5-5      8     8.5k   $0.001  document the [ignore] table in docs/configuration.md: it lists file names tid...
k3x9a7bq  2026-12-23 05:47:26  claude-haiku-5-5     24    13.7k   $0.004  what does this repository do? keep it short
```

- `ask` and `chat` start a fresh session. `--continue`
  continues the newest session in the directory, `--session <id>`
  continues any session, and `--fork` continues in a copy.
- `cosmic agent show` prints the newest session as Markdown, and
  `--session <id>` prints another. Your words are a block quote, the
  agent's words are plain text, and what the agent did is folded in
  `<details>`. With `--follow`, `cosmic agent show` keeps printing as
  the session runs: `cosmic agent show --follow > talk.md` writes the
  talk to a file. `--json` prints each message as a line of JSON for a
  program.
- When a tool output is too long for the model, cosmic cuts it and adds
  a note at the top with the output's id. In a `run` program,
  `Host.output(id)` reads the full output from the database, and
  `Host.history(query)` runs one read-only SQL statement on the
  database. Both see every session.
- A run that ends in the middle of a turn, by a crash or a kill, loses
  nothing: `cosmic agent resume` finishes the turn. Ctrl-C stops the
  turn, and there is nothing to resume.

## other ways in

- A word `-` in `ask`'s prompt stands for all of standard input, and
  `ask` with no words reads its whole prompt from standard input:
  `cosmic agent ask 'summarize this:' - < notes.txt`, or
  `(echo 'read this:'; cat notes.txt) | cosmic agent ask -`.
- `cosmic agent chat` takes one prompt per line until `/exit`. A line
  typed while the model works steers it.
- `cosmic agent ask --json` prints each event as a line of JSON, with
  the tokens and cost of each request, for scripts.
- `cosmic serve agent` gives other programs conversations with
  `cosmic agent` as files (`cosmic help serve`).
- [`cosmic.agent`] runs the loop in your own program, with its own tools
  and `before` and `after` hooks. [`cosmic.agent.show`] formats its
  events as the verb does, given a layout for run's code.
- `cosmic help agent` lists every option.

## in a container

The sandbox mounts its own `/proc`. Apple's `container` (1.7) masks
parts of `/proc` (`/proc/keys`, `/proc/timer_list`), so the kernel
refuses that mount. The session does not start, and `cosmic agent` says
why. You have two options. Start the container with
`--cap-add CAP_SYS_ADMIN`, and unmount the masks as root before you
start the agent as an ordinary user. Or run the session with
`--sandbox off`, which makes the container the only boundary: the
agent's commands can then read and change all that the agent's user can,
including an API key kept in the container.

In Docker, a session needs the two options below. The first unmasks
`/proc`, which also lets the container's root write `/proc/sys`. The
second allows creating a user namespace with a root user, which Docker's
own profile refuses:

```text
docker run --security-opt systempaths=unconfined \
  --security-opt seccomp=unconfined ... \
  sh -c 'mkdir -p /home/agent &&
    chown -R 1000:1000 /repo /home/agent && cd /repo &&
    exec env HOME=/home/agent setpriv --reuid=1000 --regid=1000 \
      --clear-groups cosmic agent ask "what is here?"'
```

- `cosmic` must be where that user may run it, so not beneath `/root`.
- On a bind mount, `chown` changes the host's files. In that case, leave
  `/repo` out of `chown`, and use the ids of the checkout's owner (if
  not root) in the `chown` of `/home/agent` and in `setpriv`.
- `seccomp=unconfined` drops all of Docker's profile. Adding only
  `unshare`, `mount`, `umount2`, `mount_setattr`, `open_tree`,
  `move_mount` and `pivot_root` to the default profile is enough, and
  better, as [`internal/ci/leg_container.tl`] does.
- A host with AppArmor (Ubuntu, Debian) also needs
  `--security-opt apparmor=PROFILE`: Docker's profile with `mount`,
  `umount`, `pivot_root` and `userns` allowed, as
  [`internal/ci/leg_container.tl`] loads. If the host's
  `kernel.apparmor_restrict_unprivileged_userns` is 1, set it to 0. That
  lifts the restriction for every program on the host.

Start the agent as an ordinary user, not as root. Even when started as
root, the agent's commands run as another user. That user can access
root-owned paths (to write the checkout or use the agent's home) only
through an idmapped mount. An overlay file system, which containers
usually use, refuses that mount, so startup fails. Starting as root
needs `--cap-add SYS_ADMIN` and volumes for both the checkout and root's
home: `-v repo:/repo -v home:/root`. The container's root is then close
to the host's root, so do this only on a machine you can lose.

[`cosmic.agent.judge`]: ../../cosmic/agent/judge.tl
[`cosmic.agent.loop`]: ../../cosmic/agent/loop.tl
[`cosmic.agent.policy`]: ../../cosmic/agent/policy.tl
[`cosmic.agent.show`]: ../../cosmic/agent/show.tl
[`cosmic.agent`]: ../../cosmic/agent/init.tl
[`cosmic.factotum.srv`]: ../../cosmic/factotum/srv.tl
[`Host.bash`]: ../../cosmic/agent/host.tl
[`Host.check`]: ../../cosmic/agent/host.tl
[`Host.edit`]: ../../cosmic/agent/host.tl
[`Host.git_add`]: ../../cosmic/agent/host.tl
[`Host.git_commit`]: ../../cosmic/agent/host.tl
[`Host.git_diff`]: ../../cosmic/agent/host.tl
[`Host.git_log`]: ../../cosmic/agent/host.tl
[`Host.git_status`]: ../../cosmic/agent/host.tl
[`Host.modules()`]: ../../cosmic/agent/host.tl
[`Host.rename`]: ../../cosmic/agent/host.tl
[`Host.reply`]: ../../cosmic/agent/host.tl
[`Host.show`]: ../../cosmic/agent/host.tl
[`Host.source`]: ../../cosmic/agent/host.tl
[`Host.test`]: ../../cosmic/agent/host.tl
[`Host.unused`]: ../../cosmic/agent/host.tl
[`Host.uses`]: ../../cosmic/agent/host.tl
[`Host.write`]: ../../cosmic/agent/host.tl
[`Host`]: ../../cosmic/agent/host.tl
[`Http.fetch`]: ../../cosmic/http/init.tl
[`internal/ci/leg_container.tl`]: ../../internal/ci/leg_container.tl
