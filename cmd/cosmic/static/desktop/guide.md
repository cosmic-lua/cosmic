cosmic is one file: a typed language, its checker, a database, a web server, and tools around them. It runs on your computer, and here in your browser, where your files stay. This is a way through it. Each button below types its line in the terminal and runs it.

## 1. The sky is a file

The picture behind these windows is `sky.svg`, and a program of 50 lines draws it: it reads a CSV file into a database, and writes a drawing. Nothing was installed: SQLite, SVG and the rest are part of cosmic.

Draw the sky:

```sh
cosmic sky.tl
```

Change a color near the top of the program, then press Run:

```sh
edit sky.tl
```

Any picture that you or an agent write as `sky.svg` is your sky. Without the file, it is dark again:

```sh
rm sky.svg
```

## 2. Mistakes show before anything runs

This program has one. It would print a line before it reaches it, and you will not see that line: cosmic checks the whole program first, and says how to mend it.

Run it, and read the answer:

```sh
cosmic lost.tl
```

Mend it, and press Run:

```sh
edit lost.tl
```

A click with Cmd, or Ctrl where this is no Mac, opens what a word names: on `lost.tl:3` in the answer above, the editor opens at that line.
It works in every window, for files, their lines and sites.

## 3. Ask a file a question

CSV, JSON and SQLite files all answer SQL.

Find the five brightest stars:

```sh
cosmic sql "SELECT name, constellation FROM stars ORDER BY magnitude LIMIT 5" stars.csv
```

Keep a note in a database, and read it back:

```sh
cosmic notes.tl Look up tonight; cosmic sql "SELECT * FROM note" notes.db
```

## 4. Small tools, one command

What you would otherwise install, or look for on the web.

Fetch JSON, and pick one value:

```sh
cosmic fetch https://api.github.com/repos/cosmic-lua/cosmic > repo.json; cosmic json $.description repo.json
```

Draw a QR code:

```sh
cosmic qr https://use.cosmic.as
```

Find the date in 90 days:

```sh
cosmic time add now 90d
```

Make a zip file:

```sh
cosmic archive create sky.zip stars.csv sky.tl && cosmic archive list sky.zip
```

Get the digest of a file:

```sh
sha256sum stars.csv
```

See them all:

```sh
cosmic help
```

## 5. It explains itself

Every function has its page and an example that the tests run. When you write what cosmic does not have, it names what to use.

Look a function up:

```sh
cosmic docs Svg.circle
```

Search for what you want to do:

```sh
cosmic docs "read a csv file"
```

Write it the way other Lua does:

```sh
cosmic -e 'print(os.time())'
```

Try things a line at a time. Begin with `Json.encode({ star = "Vega" })`:

```sh
cosmic repl
```

## 6. Take it home

The language, the library, the tools and these pages are one file. It runs on Linux and macOS, and in this tab.

See what is inside:

```sh
cosmic bom
```

Copy the lines that get it for your computer:

```text
base=https://github.com/cosmic-lua/cosmic/releases/latest/download; curl -fsSLO "$base/cosmic" -O "$base/SHA256SUMS" && grep "  cosmic$" SHA256SUMS | shasum -a 256 -c && chmod +x cosmic
```

## 7. Change a repository on GitHub

Clone, edit, commit and open a pull request, with git's own words.

Clone a public repository, which needs no key:

```sh
git clone https://github.com/octocat/Hello-World
```

A clone here has the newest commit alone, and `--depth 50` brings more. To send changes, you need a repository that you may
write to.

Sign in to GitHub. Enter the code that this shows on GitHub's page, then choose the repositories at the address that it
gives:

```sh
cosmic agent key github
```

Say who commits:

```console
git config --global user.name "Your name"; git config --global user.email you@example.com
```

Clone your repository, and start a branch:

```console
cd && git clone https://github.com/OWNER/NAME && cd NAME && git switch -c from-a-tab
```

Change a file, with `edit README.md` for one. Then look at what changed:

```sh
git diff
```

Commit it, and open the pull request:

```console
git add . && git commit -m "Say what changed" && git pr
```

Agents and programs use the sign-in too, once you let them connect to api.github.com. `cd`
brings you back to the files of this guide, and `cosmic agent key github --clear` forgets it. Each browser signs in by itself: the sign-in does not go along
with a stored desktop.

## 8. Make this tab yours

None of the above needs these.

Join your tailnet, and open its sites here:

```sh
cosmic tailscale up
```

A machine of your tailnet that offers itself as an exit node, `home` say, takes this tab to any site, also those that a
browser keeps from other pages: `cosmic tailscale up --exit-node home`

The machines are files, and to open one of their ports is to connect to it. This lists those that are there, talks to a port of `home`, and waits
for the next machine that calls this one:

```sh
grep -l '"online":true' /net/peers/*/status
{ echo hello >&3; cat; } 3<> /net/peers/home/tcp/9000 <&3
cat /net/listen/8000
```

Set a key of OpenRouter, or `anthropic` or `openai` in its place, then ask a model with cosmic as its tool: `cosmic agent ask`:

```sh
cosmic agent key openrouter
```

Give a key only where it is asked for. The key above is not shown, and no agent sees it. `read -s` does the same for a key of your own, which the
programs that you start in that terminal then have, an agent too, until `unset TOKEN`:

```sh
read -s -p 'Token: ' TOKEN; export TOKEN
```

The agent sees this desktop: it reads, opens, draws in and arranges windows. It reads all that the windows hold, a key that you print too. Before it opens a site or reaches a host, a small model weighs that by what you asked for (auto mode), and you are asked where it is not sure; `cosmic desktop hosts auto off` has you asked each time. If your desktop is stored, “Was this wrong?” beside a decision tells the owner of the store, who alone can read what you send. The rest of the desktop is free to it. A text that you had not saved stays with its window when that closes, and what was in a file before it changed it stays in `.old/`:

```sh
cosmic agent ask "Draw a clock that ticks on the right, and put my terminal on the left half."
```

The windows are files too, so a script arranges them, and `$WINDOWID` is the id of the terminal it runs in. On a
wide screen this puts them side by side, each 280 pixels wide at least, and `place 50% 0 50% 100%` is the right half:

```sh
set -- $(grep -l '"open":true' /dev/windows/*/ctl); i=0
for window; do echo place $((i * 100 / $#))% 0 $((100 / $#))% 100% > $window; i=$((i + 1)); done
```

This fills the desktop with this terminal, and keeps in `.place` where it was, so `cat .place > /dev/windows/$WINDOWID/ctl` puts it back:

```sh
sed -E 's/.*"x":(-?[0-9]+),"y":([0-9]+),"width":([0-9]+),"height":([0-9]+).*/place \1 \2 \3 \4/' /dev/windows/$WINDOWID/ctl > .place
echo place 0 0 100% 100% > /dev/windows/$WINDOWID/ctl
```

`label build` puts a word of yours behind the title of a window, by which `grep -l '"label":"build"' /dev/windows/*/ctl` finds it, and `cat /dev/events` tells what happens: which window is in front, which one moved, and more. A program of yours in `desktop.tl` runs from the start of the desktop, so it can read them
and lay out the windows your way, by keys of yours too: `cosmic docs desktop-apps` has one.

A line that a program writes to `/dev/windows/$WINDOWID/bar` stands beside the title of that window, and one to `/dev/bar` in the bar of the desktop itself. An empty line takes it out. `cosmic docs desktop-apps`
has a clock for your `desktop.tl`:

```sh
date > /dev/bar
```

A window with a talk in it has two more files. What you write to `in` is a message to the agent there, which says that it came from a line in a terminal, and `session` gives
each message as JSON, then the next ones as they come:

```console
echo "How far are you?" > /dev/windows/k7f2/in
```

`/dev/clipboard` is the clipboard of your computer. What you write there is copied, and you can paste it in any other program. A read gives
what you copied last, here or in another program:

```console
wc -l notes.md > /dev/clipboard
sort /dev/clipboard > sorted.txt
```

`cat /dev/windows/k7f2/settings` shows what can be set of a window, and `echo wrap off > /dev/windows/k7f2/settings` sets one of them; `open` shows that
file in an editor, where Save sets them. What new editors and apps begin with is in a file of yours, by the name of the file or the app, or for each `editor`:

```sh
echo '*.md: wrap off' >> ~/.config/cosmic/settings
```

One setting is there for every window: `tag`, the commands that stand as buttons under its title. A press runs one in a terminal, beside the file of the
window, whose name is `$file`. What you selected there, or else what is lit, is the file `$selection`, as in `wc -w $selection`. The `+` in a title bar lets you type them for that window, with `;` between two, and `Settings` among them opens its settings. Words
such as `make this shorter` go to the chat that you wrote to last, with what is selected or lit. On a phone, press the line above the bar to see them as a list:

```sh
echo '*.md: tag wc -w $file; Settings' >> ~/.config/cosmic/settings
echo '*.tl: tag cosmic check $file; cosmic test $file' >> ~/.config/cosmic/settings
```

`open` with the name of a window or an app, such as `open files`, opens that at once, and needs no terminal. The desktop has a `tag` too: press beside the windows, and a menu opens that
begins with those commands and goes on with the windows and your apps. On a phone the menu is below the list of windows. You may close every window, the last terminal
too; the menu brings one back:

```sh
echo 'desktop: tag cosmic desktop status; Settings' >> ~/.config/cosmic/settings
```

A line in the same file has the windows stand in columns that share the whole desktop, whatever is in them. A window that you drag goes to the
column where you let go of it. `layout free` leaves them where you put them:

```sh
echo 'desktop: layout columns' >> ~/.config/cosmic/settings
```

You also say what a text opens. Put rules in the file `open.tl`, and a click with Cmd or Ctrl, a tap on a phone, and `open` go by them first:

```teal
local Open = require("cosmic.open")
Open.run({
  { match = [[#(\d+)]], site = "https://github.com/cosmic-lua/cosmic/pull/$1" },
  { match = [[note:(\w+)]], file = "notes/$1.md" },
  { match = [[commit ([0-9a-f]{7,})]], command = "git show $1" },
  { match = [[ask: (.+)]], comment = "Look into this: $1" },
})
```

A `site` still asks, a `command` only stands at the prompt until you press Enter, and a `comment` waits as a message to the agent, with the line.
`cosmic docs cosmic.open` tells more.

One block of the text in front is always lit. Scroll, and the light moves with you; press somewhere, and it goes there. Press what is lit, and it takes the line, the
word, and then the block again. On a phone, press the microphone: what you say goes to the agent with what is lit, and with its file and line. Text that you select counts first. At
the end of a terminal and of a chat nothing is lit: scroll up, and it is.

In an editor, press what is selected, and more is selected: the text in quotes, the line and the block, and then the word again.
What these presses go through is yours too, in the second list of `open.tl`. With this, the light takes whole functions, one after another:

```teal
Open.run({}, { { name = "Block", match = [[(?ms)^local function .*?^end$]] } })
```

A window that you close stays there if it held something of its own: a talk with the agent, what you did in a terminal, or a text that
is not saved. `grep -il heron /dev/windows/*/body` finds an old talk, `open k7f2` brings that window back, and `rm -r /dev/windows/k7f2`
removes it for good.

The bar of `open chat` lists the models, and `cosmic agent model` does too: the one that you choose answers from then on.

`open chat` is a window to talk with it, and `open agent` opens one more agent, with a chat of its own. Select words in any window, and
buttons stand beside them: Open is there where they name a file or a site, Run has a terminal run them, and Comment lets you speak of them. Comment opens a line
for your remark: Add keeps it for later, so that you can read on and remark on more, and Send sends all that wait. So does `send` in a
terminal, and `tell k7f2 WORDS` says something at once to the agent of that window. Behind a line, `comment` speaks of what it prints:

```sh
cosmic check 2>&1 | comment what do I do about this
```

The pencil in a title bar, or `open pen`, lets you draw and write on a window or over all of them. Ask then takes what you marked to
the agent. Two fingers zoom while you draw, as Ctrl with the wheel does. All of it is the file `marks.svg`, which says in words what each mark is on, and `rm marks.svg` wipes it off:

```sh
grep title marks.svg
```

An agent can also draw an app that stays. Ask one: "Make a side panel app that shows my agents."

An app is a file in `apps`, and it opens again with the desktop. `open NAME` opens one that you closed, and `rm` ends it. If
one is in your way at the start, add `?plain` to the address: the desktop starts without apps and without your `desktop.css`.

Lock what this tab keeps with a passkey:

```sh
cosmic desktop lock
```

See the version, whether the lock and your networks are on, and what runs in your windows. `cosmic desktop update` loads a newer version when there is one:

```sh
cosmic desktop status
```

Go on at another computer, with all that is here in one file:

```sh
cosmic desktop download
```

The file is a cosmic that runs on a Mac and on Linux, and `sh my-cosmic desktop` opens this desktop there. The page shows its
key once: keep it in your password manager.
