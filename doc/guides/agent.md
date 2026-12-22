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

Add the `export` line to `~/.bashrc` or `~/.zshrc` to keep it. With no
key, the agent stops before it sends anything, and exits 2:

```text
$ cosmic agent ask 'hi'
cosmic: agent: ask: no credential: set ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN, or federation's variables (cosmic docs cosmic.agent.auth)
```

`cosmic docs cosmic.agent.auth` lists the other ways to sign in: an
OAuth token, or Workload Identity Federation for CI with no stored key.

To use OpenRouter instead, make a key at https://openrouter.ai/keys,
export it as `OPENROUTER_API_KEY`, and name a model with its maker and name:

```text
export OPENROUTER_API_KEY="$(cat ~/.config/openrouter/key)"
cosmic agent ask --model anthropic/claude-haiku-4.5 'hi'
```

A model name with a slash selects OpenRouter. `--provider
anthropic|openrouter` or `COSMIC_AGENT_PROVIDER` sets it outright. The
model must support tools. `cosmic docs cosmic.agent.openrouter` lists
what differs: the model itself sums up a long conversation, the cache is
not kept warm, and the cost is the one OpenRouter reports.

To show the model a picture, pass `--image` (PNG, JPEG, GIF or WebP, up
to 3.75 MiB; repeat it for more) to `ask`:

```sh
cosmic agent ask --image shot.png 'what is wrong with this page?'
```

On OpenRouter the model must take images; where it does not, the error
says so. A program passes images in `attachments` to `agent:prompt` (see
`cosmic docs cosmic.agent.attachment`).

To let the model hear a sound, pass `--audio` (WAV or MP3, up to 10 MiB;
repeat it for up to 5) with a model that
takes audio:

```sh
cosmic agent ask --model google/gemini-2.5-flash --audio memo.wav 'what is said?'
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
> for _, p in ipairs(Shell.find(".")!) do print(p) end
> local text = Fs.read("README.md") if text ~= nil then print(text:sub(1, 1500)) end
> ```
> ```output
> .git/COMMIT_EDITMSG
> .git/HEAD
> .git/config
> .git/description
> .git/hooks/applypatch-msg.sample
> .git/hooks/commit-msg.sample
> ... 45 more lines
> ```
> **tidy** sorts the files in a folder into subfolders by file type. It's MIT licensed, and its file types come from the IANA media types list.
>
> The repo holds only the README, LICENSE, and docs (install, usage, configuration, FAQ). There's no source code here.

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

> cosmic: agent: going on with session 1 (4 messages, claude-haiku-5-5)
> ```teal
> for _, p in ipairs({ "README.md", "docs/install.md", "docs/usage.md", "docs/configuration.md", "docs/faq.md" }) do
>   print("== " .. p)
>   for i, l in ipairs(Shell.lines(p)!) do print(tostring(i) .. ": " .. l) end
> end
> ```
> ```output
> == README.md
> 1: # tidy
> 2: 
> 3: tidy sorts the files in a folder into subfolders by type.
> 4: 
> 5: - [Install](docs/install.md)
> ... 46 more lines
> ```
> ```teal
> Host.edit("README.md", { { old = "(docs/config.md)", new = "(docs/configuration.md)" } })
> Host.edit("docs/faq.md", { { old = "(instal.md)", new = "(install.md)" } })
> Host.edit("docs/usage.md", { { old = "See the [FAQ](faq.md).\n", new = "See the [FAQ](faq.md).\n\n## Undo\n\nRun `tid...
> print(Fs.read("docs/usage.md")!)
> ```
> ```output
> # Usage
>
>     tidy ~/Downloads
>
> tidy moves each file into a folder named for its type: `images/`,
> `documents/`, `archives/` and `other/`.
> ... 9 more lines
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
> +Run `tidy --undo` to move the files back. tidy only moves files, it never deletes them.
> ```
> I fixed three broken links and added the Undo section:
>
> - **`README.md`**: `docs/config.md` → `docs/configuration.md`
> - **`docs/faq.md`**: `instal.md` → `install.md`
> - **`docs/usage.md`**: added an `## Undo` section, so the `usage.md#undo` link in the FAQ now resolves. It says to run `tidy --undo` and that tidy only moves files, never deletes them.
>
> I checked the other links by reading the files, and they point to real files and anchors. I didn't run any link checker.

To check the work, ask again, or look with your own tools
(`git diff`). A program the checker refuses runs nothing, and the
refusal goes back to the model as an error:

```sh
cosmic agent ask --continue 'now check every relative link in every .md file, including #anchors, and list any that are still broken'
```

> cosmic: agent: going on with session 1 (10 messages, claude-haiku-5-5)
> ```teal
> local mds = {}
> for _, p in ipairs(Shell.find(".", ".md")!) do
>   if not p:find("^%./%.git/") then mds[#mds + 1] = p end
> end
> local function slug(h: string): string
>   local s = h:lower():gsub("[^%w%s%-_]", ""):gsub("%s", "-")
>   return s
> end
> local anchors: mut {string: {string: boolean}} = {}
> local function anchorsOf(path: string): {string: boolean}
>   if anchors[path] ~= nil then return anchors[path] end
>   local set: mut {string: boolean} = {}
> ... 43 more lines
> ```
> ```error
> The checker refused the snippet, so it did not run:
> run.tl:1:13: this literal has no items and no type to make it from (literal_needs_type): declare the type: `local nam...
> run.tl: 1 error of literal_needs_type in its bodies on line 1; follow the fix above
> run.tl:11:39: `anchors[path]` is `{string: boolean}?` (an index read may be nil), where `{string: boolean}` is wanted...
> run.tl: 1 error of index_may_be_nil in its bodies on line 11; follow the fix above
> run.tl:35:16: `file` is `string?`, so it may be nil, and it has no method `sub` to call (nil_not_allowed): test it fi...
> run.tl: 1 error of nil_not_allowed in its bodies on line 35; follow the fix above
> run.tl:36:22: `file` is `string?`, so it may be nil, and it has no method `sub` to call (nil_not_allowed): test it fi...
> run.tl: 1 error of nil_not_allowed in its bodies on line 36; follow the fix above
> run.tl:38:62: `file` is `string?`, so it may be nil, and `..` takes strings (nil_not_allowed): test it first (`if fil...
> run.tl: 1 error of nil_not_allowed in its bodies on line 38; follow the fix above
> run.tl:38:23: `dir == "."` is a boolean and `file` is `string?`: `and` answers the left operand when it is false (or_...
> ... 9 more lines
> ```
> ```teal
> local mds: mut {string} = {}
> ...
> ```
> ```output
> 13 relative links checked, 0 broken
> ```
> All 13 relative links across the five `.md` files resolve, including the `#anchor` links. Nothing is still broken.
>
> The links checked are in `README.md`, `docs/install.md`, `docs/usage.md`, `docs/configuration.md` and `docs/faq.md`. External URLs were skipped.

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
- [`Host.edit`] (exact replacements, `{ { old = "...", new = "..." } }`, each old text in the file once) and [`Host.write`].
- [`Fetch.request`] (`url, options?`): an HTTP request to a public address
  with `--network`, or to a `--connect` target. It follows no
  redirect.
- [`Host.git_status`], [`Host.git_diff`], [`Host.git_log`], [`Host.git_add`]
  and [`Host.git_commit`]: the repository, read and committed with no git
  program and no hook.
- [`Host.check`]: checks a file the program wrote, by its type, and
  [`Host.test`] runs a cosmic project's tests.
- [`Host.uses`], [`Host.rename`] and [`Host.unused`]: where a cosmic
  project's names are used, a name changed everywhere, and the functions
  that nothing uses.
- [`Host.reply`]: the turn's whole answer, with values the program found.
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
  "docs":  {"url": "https://docs.example.com/mcp"}
}}
```

A program calls the server `notes` by `require("mcp.notes")`. A server
with a `command` runs in a sandbox of its own, which reaches only what a
`policy` beside the command grants. A server with a `url` is asked with
no credential: the config takes no token and no OAuth sign-in, so a
server that wants one refuses the call with HTTP 401.
`cosmic docs cosmic.agent.mcp` has the whole form.

## the sandbox

`cosmic agent policy` prints what the tools may reach here, path by
path, with the same flags, before you run anything. Here, paths in
your home are shown as `~`:

```text
$ cosmic agent policy
programs: none run without --commands: the sandbox lets no file but cosmic's own run, whatever x the grants below give
home: ~/.cache/cosmic/agent/home, kept between sessions, 0.0 KB (cosmic agent policy clear-home empties it)
network: none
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
- **Git.** `.git` is capped to r, as are the git directories of a
  worktree, so no command writes a hook or a config. `git commit` by
  [`Host.bash`] fails for that reason. [`Host.git_add`] and
  [`Host.git_commit`] commit, because the agent's own process does it.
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
- **Network.** There is none.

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
- `--grant path[:rwxc]`: one more path, read alone unless the letters
  say more.
- `--uncap dir`: commands may make and change git repositories in this
  directory below the working one. Elsewhere there, a repository is read
  alone, and one a command makes (`git clone`, `cargo new`) is renamed
  `.git.refused` once the command ends, because git runs the hooks and
  config of any repository it is run in. Run no git of your own in `dir`
  that you would not let the agent run. It holds for other agents live in
  the same tree too, and a link a command makes to `dir` from elsewhere is
  renamed.
- `--sandbox off`: no sandbox. The tools get your user's rights and
  environment, your API key included.

With no network, a fetch fails, and the model says so:

```sh
cosmic agent ask 'do the external (http) links in the docs still work?'
```

> ...
> ```teal
> local r = Fetch.request("https://www.iana.org/assignments/media-types/media-types.xhtml", { any_status = true })!
> print(tostring(r.status))
> for k, v in pairs(r.headers) do
>   if k:lower() == "location" then print("location: " .. tostring(v)) end
> end
> ```
> ```error
> (no output)
> Error: run.tl:1: fetch: https://www.iana.org/assignments/media-types/media-types.xhtml: http: cannot connect: www.iana.org:443: name not found
> ```
> I couldn't check the links: there's no network access here, so the one external link I found could not be fetched.
>
> ...

With `--continue --network`, the same session goes on:

```sh
cosmic agent ask --continue --network 'ok, try again'
```

> cosmic: agent: going on with session 4 (8 messages, claude-haiku-5-5)
> ```teal
> local r = Fetch.request("https://www.iana.org/assignments/media-types/media-types.xhtml", { any_status = true })!
> print(tostring(r.status))
> for k, v in pairs(r.headers) do
>   if k:lower() == "location" then print("location: " .. tostring(v)) end
> end
> ```
> ```output
> 302
> location: /assignments/media-types
> ```
> ```teal
> local r = Fetch.request("https://www.iana.org/assignments/media-types", { any_status = true })!
> print(tostring(r.status))
> ```
> ```output
> 200
> ```
> The link works now, but it redirects. `https://www.iana.org/assignments/media-types/media-types.xhtml` returns a 302 to `/assignments/media-types`, which returns 200. The link is in `README.md` line 12. You could update it to `https://www.iana.org/assignments/media-types` to skip the redirect, but it still works as written.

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
> print(Fs.read("docs/configuration.md")!)
> print("---")
> for _, h in ipairs(Shell.grep("ignore", Shell.find(".", ".tl")!, { syntax = "plain" })!) do
>   print(h.path .. ":" .. tostring(h.line) .. ": " .. h.text)
> end
> for _, h in ipairs(Shell.grep("ignore", Shell.find(".", ".toml")!, { syntax = "plain" })!) do
>   print(h.path .. ":" .. tostring(h.line) .. ": " .. h.text)
> end
> ```
> ```output
> # Configuration
>
> tidy reads `~/.config/tidy/rules.toml` if it is there.
>
>     [images]
>     folder = "pictures"
> ... 6 more lines
> ```
> cosmic: agent: ask: the turn's budget is spent: 2 requests, of 2; go on with `cosmic agent ask --session 3 'go on'` and a larger --budget

On OpenRouter, a summary of the conversation can reach the limit. One
more request then goes, so that its reply keeps the summary. If the
summary or that request fails, the turn ends at once.

A turn that its budget ended exits 1. To go on, send a prompt with a larger budget:

```sh
cosmic agent ask --continue --budget turns=6 'go on'
```

> cosmic: agent: going on with session 3 (5 messages, claude-haiku-5-5)
> ...
> ```teal
> Host.edit("docs/configuration.md", { { old = "The [ignore] table is not documented yet.\n", new = "## [ignore]\n\nThe...
> print(Fs.read("docs/configuration.md")!)
> ```
> ```output
> # Configuration
>
> tidy reads `~/.config/tidy/rules.toml` if it is there.
>
>     [images]
>     folder = "pictures"
> ... 7 more lines
> ```
> edit docs/configuration.md
> ```diff
> @@
> -The [ignore] table is not documented yet.
> +## [ignore]
> +
> +The `[ignore]` table lists file names that tidy never moves.
> ```
> I replaced the placeholder in `docs/configuration.md` with a short `[ignore]` section:
>
> > ## [ignore]
> >
> > The `[ignore]` table lists file names that tidy never moves.
>
> The repo has no tidy source code, only docs and `.git`, and a search of every file found no other mention of `[ignore]`. So I could not check the wording against the implementation. It comes from your description. The table's key format and whether matching is by exact name or pattern are not documented, because I couldn't confirm them. Tell me the format and I'll add an example.

`--model sonnet` costs less than the default, `opus`, and `--model haiku`
costs least: its list price is a twentieth of sonnet's. A session keeps
the model it used last, until `--model` names another. `--effort low`
to `max` sets how hard the model thinks (default `low` for haiku, which
cost a quarter more at `medium` on the same evals and passed no more, and
`medium` for the rest).

## sessions

Each session is kept in `sessions.db`, in `$XDG_DATA_HOME/cosmic/agent`
(by default `~/.local/share/cosmic/agent`): each message, each tool's
whole output, and each request with its tokens and cost. It is
written before it is shown.

```text
  id  started              model              msgs  context     cost  first prompt
   4  2026-11-25 21:47:06  claude-haiku-5-5     14     7.5k   $0.001  do the external (http) links in the docs still work?
   3  2026-11-25 21:46:54  claude-haiku-5-5     11     8.7k   $0.002  document the [ignore] table in docs/configuration.md: it lists file names tid...
   2  2026-11-25 21:46:49  claude-haiku-5-5      6     6.8k   $0.001  how would you document the [ignore] table in docs/configuration.md? it lists ...
   1  2026-11-25 21:46:34  claude-haiku-5-5     16    12.1k   $0.004  what does this repository do? keep it short
```

- `ask`, `chat`, `rpc` and `serve` start a fresh session. `--continue`
  goes on with the newest one in the directory, `--session <id>` with
  any session, and `--fork` in a copy.
- `cosmic agent show` prints the newest session as Markdown, and
  `--session <id>` another.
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
- `cosmic agent serve` runs one session, as `rpc` does, and shows it as
  a web page at `127.0.0.1` (`--port`, default 8765). It prints a URL
  with a secret token; open it once and the browser keeps a cookie. The
  page sends prompts, with images and sounds, steers and stops a turn.
  Close the page and the session goes on; reopen it and the page shows
  what happened.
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
   Mac: `container logs cosmic-agent`. A page opened without the URL
   gives 401:
   `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8765/`.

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

[`cosmic.agent.policy`]: ../../cosmic/agent/policy.tl
[`cosmic.agent.show`]: ../../cosmic/agent/show.tl
[`cosmic.agent`]: ../../cosmic/agent/init.tl
[`Fetch.request`]: ../../cosmic/fetch.tl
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
[`Host.test`]: ../../cosmic/agent/host.tl
[`Host.unused`]: ../../cosmic/agent/host.tl
[`Host.uses`]: ../../cosmic/agent/host.tl
[`Host.write`]: ../../cosmic/agent/host.tl
[`Host`]: ../../cosmic/agent/host.tl
