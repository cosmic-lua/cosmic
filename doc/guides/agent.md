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

The agent calls the Claude API directly, so it needs a credential for
it, most simply an Anthropic API key. A Claude.ai subscription alone
does not give API access.

1. Sign in at [console.anthropic.com](https://console.anthropic.com).
2. Add credits, and set a monthly spend limit. That limit is the hard
   cap on what any key can spend.
3. Under API keys, make a key. It starts with `sk-ant-`, and the
   console shows it once.
4. Keep it in a file of its own, and read it into your shell:

```text
mkdir -p ~/.config/anthropic && chmod 700 ~/.config/anthropic
# paste the key into ~/.config/anthropic/key, then:
chmod 600 ~/.config/anthropic/key
export ANTHROPIC_API_KEY="$(cat ~/.config/anthropic/key)"
```

Or let the agent keep it: `cosmic agent key anthropic` asks for the key,
does not show it, and writes it to a file that you alone can read and that
the agent's sandboxed tools cannot. `cosmic agent key` says which keys are set, and
`cosmic agent key anthropic --clear` forgets one. It takes `openai`,
`gemini` and `openrouter` too. `cosmic agent key github` signs in to GitHub with a
code, so that the agent can push branches and open pull requests as you where
cosmic's GitHub App is installed; `--app ID` takes an App of yours instead, by
its client id, with device flow on. A key in the
environment comes first. With no
key, the agent stops before it sends anything, and exits 5:

```text
$ cosmic agent ask 'hi'
cosmic: agent: ask: no credential: set ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN, or federation's variables (cosmic docs cosmic.agent.auth); or OPENAI_API_KEY, GEMINI_API_KEY or OPENROUTER_API_KEY; or keep a key with cosmic agent key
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

The model's name selects the provider: one with a slash is OpenRouter's.
`--provider anthropic|openai|gemini|openrouter` or `COSMIC_AGENT_PROVIDER` sets
it outright. With no model named, the first of Anthropic, OpenAI, Google
and OpenRouter whose key is set answers, and a line says which. Each key goes to its
own provider alone.

To ask another model from now on, choose it by a name that `--model` takes. With no
name, the command lists the models there are a key for, and marks the one that a fresh
session asks:

```text
$ cosmic agent model haiku
Fresh sessions ask claude-haiku-5-5, by anthropic. One that is there goes on with its own model, until --model or /model names another.
$ cosmic agent model
  opus  claude-opus-5-6  anthropic
  sonnet  claude-sonnet-5-6  anthropic
* haiku  claude-haiku-5-5  anthropic
```

`cosmic agent model --clear` forgets the choice. In a `chat`, `/model sonnet` goes on
with another model from the next prompt on, and `/model` says which one answers.
`/clear` begins anew: the model reads nothing of what was said so far, and
`cosmic agent show` still prints it.

A model of OpenRouter must support tools. `cosmic docs cosmic.agent.openrouter` lists
what differs: the cache is not kept warm, and the cost is the one
OpenRouter reports.

To show the model a picture, pass `--image` (PNG, JPEG, GIF or WebP, up
to 32 MiB; repeat it for more) to `ask`. A large one is first made smaller,
with no side over 2576 pixels, the most that Claude reads:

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

The Claude API takes no audio, so on it the command refuses before it
sends anything. A program passes sounds in `attachments` to `agent:prompt`
(see `cosmic docs cosmic.agent.attachment`).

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

- `teal`: a `run` program, laid out as `cosmic fix` lays out a file.
  The fence names the language, so a viewer colors it.
- `console`: a `bash` command of an older session, behind `$ `.
- `output`: the first 6 lines of what `run` printed.
- `error`: the first 12 lines of what a call that failed said.
- `diff`: each [`Host.edit`] a `run` program made, after its output
  and a line `edit <path>` (an older session's `edit` calls show the
  same way). `@@` starts each replacement, `-` marks what it takes
  out, `+` what it puts in, and a line that starts with a space is
  unchanged context.

Each [`Host.write`] a program made shows one line after its output,
not in a fence, such as `write notes.md (12 lines)`. The view keeps
about 64 KB of a program's changes, with the lines both sides share
taken out; a line `... N more changes not shown` counts the rest.

The `teal`, `console` and `diff` fences show 12 lines at most. A line
`... N more lines` says how many more there are. An older session's
`read` and `write` show one line, such as `read README.md`. A fence is longer than any
run of backticks inside it, so no line closes it early. Control
characters but tab and newline, and those that turn text around, are
taken out of all of it, so nothing moves the cursor, sends escape
sequences to your terminal or shows in another order than it is. A line and column
in an error count in the program as the model wrote it, not as shown.

The answer goes to standard output, so
`cosmic agent ask '...' > answer.md` keeps only the answer. What a
call printed shows on standard error, so a secret a call reads shows
there too.

## a change

Each `ask` starts a fresh session. `--continue` goes on with the newest
one in the directory, so the model still knows what it found. It says so
on standard error.

```sh
cosmic agent ask --continue 'fix the broken links. for the #undo link, add a short Undo section to usage.md that says what the FAQ already says.'
```

> cosmic: agent: going on with session 1 (6 messages, claude-haiku-5-5)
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

> cosmic: agent: going on with session 1 (12 messages, claude-haiku-5-5)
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

The model is offered one tool, `run`: a program in the cosmic
environment, in a worker kept for the session. One program does the
work of many tool calls and prints only what the model needs. The
agent type-checks it first: a refusal runs nothing and names the fix.

A `run` program reads the directory with the standard library, each
call taken with `!`, which raises where it fails, and changes it
through [`Host`], whose calls do as the commands they are named for,
give values in place of text, and raise where they fail:

- `Shell.find(dir, suffix?)!`: every file under `dir`, sorted.
- `Fs.read(path)!` and `Shell.lines(path, first?, last?)!`: a file's text,
  or its lines (some of them).
- `Shell.grep(pattern, paths, options?)!`: the lines that hold a pattern
  (a Lua pattern, plain text or a regex, by `syntax`), each as
  `{path, line, text, before, after}`, with `context` lines around it.
- [`Host.source`] (`names, paths?`): the source of a function, a type or a
  file's own variable by its name, with its comment and its lines, from
  the project's `.tl` files.
- [`Host.edit`] (exact replacements, `{ { old = "...", new = "..." } }`, each old text in the file once) and [`Host.write`].
- [`Http.fetch`] (`url, opts?`): an HTTP request to a public address
  with `--network`, or to a `--connect` target. It follows no
  redirect.
- [`Host.git_status`], [`Host.git_diff`], [`Host.git_log`], [`Host.git_add`]
  and [`Host.git_commit`]: the repository, read and committed with no git
  program and no hook.
- [`Host.check`]: checks a file the program wrote, by its type, and
  lays out a Teal file that passes, as `cosmic fix` does.
  [`Host.test`] runs a cosmic project's tests.
- [`Host.uses`], [`Host.rename`] and [`Host.unused`]: where a cosmic
  project's names are used, a name changed everywhere, and the functions
  that nothing uses.
- [`Host.reply`]: the turn's whole answer, with values the program found.
- [`Host.show`]: a picture that the model sees with the output, from a
  file or from an MCP tool.
- `Host.output(id)` and `Host.history(query)`: what the sessions
  database keeps (see "sessions" below).
- [`Host.modules()`] lists the `cosmic.*` modules a program may require,
  `Host.docs(name)` shows a module, a line for each of its functions
  (their names alone, in the largest modules), or one function whole, and
  `Host.docs("walk")` lists a line for each function a word finds,
  across them all.

`--commands` adds one call:

- `Host.bash(command)`: a shell command in the directory, under the
  same sandbox, as `{output, ok, code}`.

`cosmic agent prompt` prints what the model reads before your prompt: the
system prompt, the MCP servers and the text of `run` (not the JSON schema
of its input). It takes `--commands`, `--modules` and `--mcp`, as a session does.

Without `--commands`, the model does with `Host` and cosmic's modules
what a program would. That covers most work in a repository. To write a
commit message, it reads the change with [`Host.git_diff`], and to commit
it calls [`Host.git_add`] and [`Host.git_commit`]. With `--commands`, the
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

A program calls the server `notes` by `require("mcp.notes")`. A server
with a `command` runs in a sandbox of its own, which reaches only what a
`policy` beside the command grants. It starts in `/`, so write each path
in its command and its policy as an absolute path. A program is not run
where it lies in a directory that the sandbox lets the agent's tools
write. Name no script or package
there either: the agent does not check the arguments. A server with a
`url` is asked with no credential: the config takes no token and no OAuth
sign-in, so a server that wants one refuses the call with HTTP 401. A
`socket` is that of a program that runs already, and so can offer what it
shows and does while you use it. A session with such a server runs without a
sandbox around the agent itself, and says so; the agent's tools keep theirs.
`cosmic docs cosmic.agent.mcp` has the whole form.

## the sandbox

`cosmic agent policy` prints what the tools may reach here, path by
path, with the same flags, before you run anything. Here, paths in
your home are shown as `~`:

```text
$ cosmic agent policy
programs: none run without --commands: the sandbox lets no file but cosmic's own run, whatever x the grants below give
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

- **Files.** The tools read, write and create in the working
  directory and in their home. They read and run the system's
  programs (`/usr`, `/bin`, the directories on `PATH`), and read the
  files programs need, such as `/etc/ssl`. Nothing else is there.
- **Git.** A repository in the working directory is the commands' to
  change, its `.git` too, as are the git directories of a worktree or a
  submodule. Where a worktree's repository is not named `.git`,
  `name.git` or `.bare`, the start says so, and `--grant` adds it. So
  `git commit` works by [`Host.bash`], and [`Host.git_add`] and
  [`Host.git_commit`] work without `--commands`. A command may also
  leave a hook, or a setting such as `core.fsmonitor`. Your next git
  command there runs it outside the sandbox, with your rights. After a
  run you do not trust, look at `.git/hooks` and `.git/config` first, or
  use `--sandbox read`.
- **Programs.** Without `--commands`, no file but cosmic's own may
  run. With `--sandbox off`, a `run` program still may run one.
- **Home.** The commands get a home of their own, not yours, kept
  from one session to the next. Every session shares it, so keep
  nothing secret in it. `cosmic agent policy clear-home` empties it.
- **Temporary files.** With `--commands`, `TMPDIR` is a fresh directory
  in that home, so a test can run a program it writes there. It is
  removed when the session ends, or when a program runs out of its
  time or you stop a turn. No program runs from `/tmp`.
- **Environment.** A command gets `PATH`, `LANG`, `LC_ALL` and `TERM`
  from yours, and its own `HOME`, `TMPDIR` and the like. No other
  variable of yours is passed, so no key of yours reaches it. A command
  cannot read the arguments or environment of your other processes, nor
  list them, so `ps`, `pgrep` and `top` fail on macOS, even for its own
  children. The agent also moves its keys and tokens out of its own
  environment as it starts.
- **Network.** There is none. On Linux a command may use a loopback of
  its own, so a server can be started and tested. The host's services
  are not on it.

The kernel holds it. On Linux, a command runs in a root of its own,
where what was not granted is not there, in its own pid namespace. On
macOS it runs under Seatbelt. A `run` program runs in a worker held
to the same grants.
[`cosmic.agent.policy`] holds the details.

These flags change it:

- `--sandbox read`: the tools change nothing. Use it for advice.
- `--network`: the tools may reach public addresses. `SSL_CERT_FILE`
  goes with it, so a proxy that signs with its own root is trusted.
- `--connect host:port`: one more target. An address written out may
  be loopback or private (`--connect 127.0.0.1:8123`).
- `--auto`: auto mode. A small model, the judge, says whether the tools
  may connect to a host that no flag names. It reads what you wrote,
  what the agent had told you right before, and the code that asks, and
  nothing that a tool said; for a path it also reads where the agent works. What you pipe into `ask` counts as your
  words. It leaves a mail address or an account that you did not write, or
  agree to where the agent asked, to you. Its yes holds for that host while the
  calls of that reply run, and its no gives the model a reason. After 3
  refusals in a row, or 20 in all, it is not asked again until you write. Where it is not
  sure, `chat` asks you, and the other commands refuse. It is a model,
  so it can be wrong: a snippet it lets by, or a program that an earlier
  one left running, can send that host anything the tools can read. Its
  own requests are not counted in `--budget`. [`cosmic.agent.judge`]
  holds the details. It judges three more acts before they are made: a
  push, a pull request, and a call of an MCP tool, unless the server
  marks it as one that only reads (`readOnlyHint`) and reaches no open
  world (`openWorldHint` false). Without `--auto` these are made with
  no question. Its yes is for one of them, made once. Of a push it reads
  the commit messages and the names of the files, not what is in them.
  A push that adds more than 50 commits it cannot judge. Commits
  that the origin has only under refs that this clone never fetched
  count too, so run `git fetch` first where others pushed. Where it is not sure, a `chat` at a terminal asks you about that
  act. Elsewhere the model is told to end its turn and ask you, and the
  judge reads your answer with its question. In a `chat` at a terminal, `/auto` turns auto mode on or off
  (`/auto on`, `/auto off`).
- `--grant path[:rwxc]`: one more path, read alone unless the letters
  say more. A snippet can also ask for a path as the session runs, with
  `Host.request_access(path, "r")`: a `chat` at a terminal asks you, and
  `--auto` asks the judge. A directory opens with all that is in it,
  hidden files too. The judge decides alone only on a path to read (or
  to run programs of) in your home, with no hidden name in the path
  itself. The rest, and each path to be written, it leaves to you.
  After a yes the session starts again with the path open, and goes on
  with the same turn: programs that a snippet left running end, MCP
  servers start anew, and so does a `--budget`. One run opens at most 16
  paths. After a no the same request is not heard again until you
  write, and after three none is.
  The path is closed when the run ends. The session has to be held in a
  sandbox of its own, so not on macOS yet, nor under `rpc`.
- `--sandbox off`: no sandbox. The tools get your user's rights and
  environment, a key that is set in it included, and can read the file of the kept keys.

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

> cosmic: agent: going on with session 3 (10 messages, claude-haiku-5-5)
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
prompt. It takes any of `cost=USD`, `turns=N`, `time=N[s|m|h]` and
`tokens=N`. `turns` counts requests to the API, not prompts. The model
reads the limits with the prompt, and the first limit reached ends the
turn:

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
> cosmic: agent: ask: the turn's budget is spent: 2 requests, of 2; go on with `cosmic agent ask --session 2 'go on'` and a larger --budget

A summary of the conversation can reach the limit. One more request
then goes, so that its reply keeps the summary. If the summary or that
request fails, the turn ends at once.

A turn that its budget ended exits 1. To go on, send a prompt with a larger budget:

```sh
cosmic agent ask --continue --budget turns=6 'go on'
```

> cosmic: agent: going on with session 2 (5 messages, claude-haiku-5-5)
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

`--model sonnet` costs less than the default, `opus`, and `--model haiku`
costs least: its input and output cost a twentieth of sonnet's, or a
quarter for a prompt over 100,000 tokens. A session keeps the model it
used last, until `--model`, or `/model` in a `chat`, names another. `--effort low` to `max` sets
how hard the model thinks (default `low` for haiku, which cost a quarter
more at `medium` on the same evals and passed no more, and `medium` for
the rest).

## sessions

Each session is kept in `sessions.db`, in `$XDG_DATA_HOME/cosmic/agent`
(by default `~/.local/share/cosmic/agent`): each message, each tool's
whole output, and each request with its tokens and cost. It is
written before it is shown. `cosmic agent sessions` lists the 20 newest
of the working directory. A later recording of the `tidy` prompts left
these, so its counts differ:

```text
  id  started              model              msgs  context     cost  first prompt
   3  2026-12-23 05:47:57  claude-haiku-5-5     10     8.1k   $0.002  do the external (http) links in the docs still work?
   2  2026-12-23 05:47:49  claude-haiku-5-5      8     8.5k   $0.001  document the [ignore] table in docs/configuration.md: it lists file names tid...
   1  2026-12-23 05:47:26  claude-haiku-5-5     24    13.7k   $0.004  what does this repository do? keep it short
```

- `ask`, `chat`, `rpc` and `serve` start a fresh session. `--continue`
  goes on with the newest one in the directory, `--session <id>` with
  any session, and `--fork` in a copy.
- `cosmic agent show` prints the newest session as Markdown, and
  `--session <id>` another. Your words are a block quote, the agent's
  are plain text, and what it did is folded in `<details>`. With
  `--follow` it goes on as the session does: `cosmic agent show
  --follow > talk.md` keeps the talk in a file. `--json` prints each
  message as a line of JSON, for a program.
- A tool output too long to give the model is cut, and a note atop it
  names the output's id. In a `run` program, `Host.output(id)` reads
  it back as the database keeps it, and `Host.history(query)` runs one
  read-only SQL statement on the database. Both see every session.
- A run that ends in the middle of a turn, by a crash or a kill,
  loses nothing: `cosmic agent resume` finishes the turn. Ctrl-C
  stops the turn, and there is nothing to resume.

## other ways in

- A word `-` in `ask`'s prompt stands for all of standard input, and
  `ask` with no words reads its whole prompt there:
  `cosmic agent ask 'summarize this:' - < notes.txt`, or
  `(echo 'read this:'; cat notes.txt) | cosmic agent ask -`.
- `cosmic agent chat` takes one prompt a line until `/exit`. A line
  typed while the model works steers it.
- `cosmic agent ask --json` prints each event as a line of JSON, with
  the tokens and cost of each request, for scripts.
- `cosmic agent rpc` runs a session for another program, with JSON
  commands on standard input and events on standard output. A prompt's
  `attachments` are images and sounds, each a file's bytes in base64.
  `{"type":"history"}` tells what was said so far.
- `cosmic agent serve` runs one session, as `rpc` does, and shows it as
  a web page at `127.0.0.1` (`--port`, default 8765). It prints a URL
  with a secret token, which the page keeps for its own tab. The page
  sends prompts, with images and sounds, steers and stops a turn. Close
  the page and the session goes on; open the URL again and the page
  shows what happened.
- [`cosmic.agent`] runs the loop in a program of your own, with tools
  of its own and its own `before` and `after` hooks.
  [`cosmic.agent.show`] shows its events as the verb does, with a
  layout of run's code given.
- `cosmic help agent` lists every option.

## serve in a container

A Linux container keeps `serve` and its session apart from your own
files. This is how it runs in Apple's `container` on a Mac. Docker is
much the same.

1. Make a volume that holds all the container keeps: a Linux cosmic at
   `/work/bin/cosmic`, the checkout the agent works in at
   `/work/cosmic`, and a home for the session at `/work/home`. The home
   holds the data directory (sessions and sign-in) and the key, in
   `/work/home/.config/anthropic/key` (mode 0600).
2. Put this script in the volume as `/work/entrypoint.sh`. It makes an
   unprivileged user, and runs `serve` as that user with no
   capabilities:

```text
#!/bin/sh
set -eu
id agent >/dev/null 2>&1 || useradd --uid 1001 --home-dir /work/home --no-create-home agent
chown -R agent:agent /work/home /work/cosmic
cd /work/cosmic
exec setpriv --reuid agent --regid agent --init-groups --inh-caps=-all \
  env HOME=/work/home sh -c 'umask 077
    key=$(cat "$HOME/.config/anthropic/key") || exit 1
    export ANTHROPIC_API_KEY="$key"
    exec /work/bin/cosmic agent serve --bind 0.0.0.0 --port 8765'
```

3. Start the container. Publish the port to the Mac's loopback only,
   never to all addresses, and with the same number on both sides: the
   page takes commands only from the origin `http://127.0.0.1:8765`.

```text
container run -d --name cosmic-agent -c 2 -m 3G \
  -p 127.0.0.1:8765:8765 -v cosmic-work:/work \
  ubuntu:24.04 /work/entrypoint.sh
```

4. Read the sign-in URL from the container's log, and open it on the
   Mac: `container logs cosmic-agent`. The session's
   events without the token give 401:
   `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8765/events`.

`--bind 0.0.0.0` is needed because a published port reaches the
container's own address, not its loopback. `serve` says so when it
starts: any machine that reaches the port may try the token. Thus the
`-p` line names `127.0.0.1`. The container's own address is still
reached from its network (the Mac, other containers and VMs), and
there the token is the only guard.

The sandbox mounts a `/proc` of its own. Apple's `container` (1.7)
masks parts of `/proc` (`/proc/keys`, `/proc/timer_list`), and the
kernel then refuses that mount, so the session does not start and
`serve` says why. There are two ways past it. Start the container
with `--cap-add CAP_SYS_ADMIN`, and unmount the masks as root in the
entrypoint before `setpriv`. Or run the session with `--sandbox off`,
which makes the container the only boundary: the agent's commands can
then read and change all of `/work`, the key too.

In Docker, `serve`, `ask` and `chat` need the two options below. The
first unmasks `/proc`, which also lets the container's root write
`/proc/sys`. The second lets a user namespace be made and given a root,
which Docker's own profile refuses:

```text
docker run --security-opt systempaths=unconfined \
  --security-opt seccomp=unconfined ... \
  sh -c 'mkdir -p /home/agent &&
    chown -R 1000:1000 /repo /home/agent && cd /repo &&
    exec env HOME=/home/agent setpriv --reuid=1000 --regid=1000 \
      --clear-groups cosmic agent ask "what is here?"'
```

- `cosmic` must be where that user may run it, so not beneath `/root`.
- On a bind mount, `chown` changes the host's files. Then leave `/repo`
  out of it, and use the ids of the checkout's owner, where that is not
  root, in the `chown` of `/home/agent` and in `setpriv`.
- `seccomp=unconfined` drops all of Docker's profile. Its default with
  only `unshare`, `mount`, `umount2`, `mount_setattr`, `open_tree`,
  `move_mount` and `pivot_root` added is enough, and better:
  [`.github/scripts/seccomp-profile.sh`] writes it.
- A host with AppArmor (Ubuntu, Debian) also needs
  `--security-opt apparmor=PROFILE`: Docker's profile with `mount`,
  `umount`, `pivot_root` and `userns` allowed, as
  [`.github/scripts/leg-container.sh`] loads. Where the host's
  `kernel.apparmor_restrict_unprivileged_userns` is 1, set it to 0,
  which lifts that restriction for every program on the host.

Start the agent as an ordinary user there, not as root. As root, its
commands still run as another user, who can use what only root may (the
checkout, to write it; the agent's home) only through an idmapped
mount. An overlay, as the container's own file system usually is,
refuses that mount, and so the start fails. A start as root needs
`--cap-add SYS_ADMIN`, and both the checkout and root's home on volumes:
`-v repo:/repo -v home:/root`. The container's root is then close to
the host's root, so do this only on a machine you can lose.

[`.github/scripts/leg-container.sh`]: ../../.github/scripts/leg-container.sh
[`.github/scripts/seccomp-profile.sh`]: ../../.github/scripts/seccomp-profile.sh
[`cosmic.agent.judge`]: ../../cosmic/agent/judge.tl
[`cosmic.agent.policy`]: ../../cosmic/agent/policy.tl
[`cosmic.agent.show`]: ../../cosmic/agent/show.tl
[`cosmic.agent`]: ../../cosmic/agent/init.tl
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
