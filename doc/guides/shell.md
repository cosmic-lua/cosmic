# a shell in cosmic

`cosmic sh` is a shell with its commands built in. `ls`, `grep`, `sed`,
`awk`, `tar` and about 120 others are part of cosmic, so a script that
uses them runs the same on every machine, even where none of them are
installed.

```text
cosmic sh                       a prompt
cosmic sh -c 'ls | wc -l'       one line
cosmic sh build.sh all          a file, with a word for it
```

At the prompt, `help` lists the commands and `help sort` describes one.
At a terminal, the prompt uses the same keys as `cosmic repl`. The arrow
keys move along the line and recall earlier lines, and Tab completes a
command or file name.

## which command runs

The shell looks up a name in this order:

1. a function or an alias of the script;
2. a command of the shell itself, such as `cd`, `read` or `test`;
3. one of cosmic's own commands, such as `ls`;
4. a program on `PATH`.

Because of this order, `ls` is always cosmic's. Use a path such as
`/bin/ls` to run the machine's program. `type NAME` shows which one a
name is. `cosmic` in a script is the binary that runs the shell. `git`
runs the machine's `git`, or `cosmic git` if the machine has none.

## the language

The language is a POSIX shell: variables, quotes, `$(…)`, `$((…))`,
globs, pipes, `<`, `>`, `<<`, `&&`, `||`, `&`, `if`, `for`, `while`,
`case`, functions, `trap`, `set -e` and `set -u`. From bash it adds
`[[ … ]]`, `<<<`, `((…))`, `|&`, `&>`, `$'…'`, `${x/a/b}`,
`${x:1:2}`, `+=`, `local` and `set -o pipefail`.

The shell has no arrays, no `<(…)`, no `for ((…))` and no `{a,b}`. A
script that uses an array, `<(…)` or `for ((…))` fails with an error
message. `{a,b}` stays as written, as in other small shells.
[`cosmic sh --inferno`](inferno.md) is a shell with lists.

`grep`, `sed` and `awk` match patterns in time that grows only with the
text length. Because of that, a pattern cannot refer back to a group,
and `\(a\)\1` is refused. In an alternation such as `a|ab`, the first
alternative that matches is taken, not the longest.

## variables as files

`/env` has a file for each exported variable of the shell. The commands
of the shell use it as any directory:

```text
ls /env                   # the names
cat /env/HOME             # a value, with no newline after it
echo -n work > /env/MODE  # the same as: export MODE=work
rm /env/MODE              # the same as: unset MODE
```

A subshell, a part of a pipeline and `sh` each have their own `/env`, as
they have their own variables. A program does not see `/env`, but it has
the variables: `/bin/cat /env/HOME` fails. `ls /` does not list it.

## other names for directories

`bind SOURCE TARGET` has the directory `SOURCE` at `TARGET` too, with what is
mounted in it. `unmount PATH` takes what is mounted at `PATH`. Both are
those of Inferno, and hold for the shell and for the programs that it
starts after them. A subshell, a part of a pipeline and `sh` each change
their own names alone, so `( )` gives a program fewer:

```text
(unmount /n/laptop; cosmic program.tl)

( bind /mnt/acme /tmp/ns/mnt/acme     # to keep only some, name them
  bind /home /tmp/ns/home             # in a new directory,
  bind /tmp/ns /                      # and make it the root
  cosmic program.tl )
```

`mount ADDRESS PATH` has the files that a program serves
([`cosmic.directory`]) at `PATH`. `ADDRESS` is the path of the program's
socket, also as `unix:PATH`, or a URL for a program on another computer:

```text
mount ~/.local/state/cosmic/srv/notes.sock /n/notes
mount wss://notes.example.com/files /n/far
mount tcp://notes.example.com:564 /n/near
cat /n/far/today
```

`mount ADDRESS PATH PART` has only the directory `PART` of those files,
such as `mount notes.sock /n/2027 years/2027`. The shell connects at
once, so a wrong address fails at the `mount`, and nothing is mounted.
With `-l` (later) it does not connect: each program connects at its first
use of a file, so what serves the files can start after the `mount`.

`ns` lists what is mounted and bound in the shell, as the commands that
make it:

```text
$ mount /srv/notes /mnt/notes; bind -b ~/apps /use/apps; ns
mount /srv/notes /mnt/notes
bind -b /home/ann/apps /use/apps
```

The directories above `TARGET` and `PATH` need not be there. A bind or a
mount takes the place of what was mounted at `TARGET` or `PATH`. With a bind on `/`, a
path finds only what is in the new root. `PATH` stays as it was, so a
program is found only if its directory is there too. `/env` stays in the
shell. What the shell has open stays open.

With `-b` or `-a`, what is at `TARGET` stays, and `TARGET` has the names of
both directories. Those of `SOURCE` come before (`-b`) or after (`-a`) the
others, and the first directory that has a name gives all that is in it.
A new file is made in the directory that was at `TARGET`, or in `SOURCE` if it
comes first and the bind had `-c`. So your own programs hide those that
came with a machine:

```text
bind -bc ~/apps /use/apps       # a new app goes to ~/apps
bind -a ~/more /use/apps        # the others hide these
```

These names are for the commands of the shell and for `cosmic`. In a web
page and its app, a new root also keeps the programs that the shell
starts away from all else: other files, other services and the network
([`Directory.bind`]). On a computer they keep nobody out: a program of
the system, such as `/bin/cat`, does not see them, and a program can
still connect to a service by its socket.
What is mounted in `SOURCE` later does not come to `TARGET`, and a file cannot
be bound.

### names for every shell

The names of a shell end with it, so a `mount` in one `cosmic sh -c` is
gone in the next. The file `~/.config/cosmic/namespace`
(`$XDG_CONFIG_HOME/cosmic/namespace`) has those that each `cosmic sh` and
`cosmic sh --inferno` begins with. Its lines are `bind`, `mount` and
`unmount`, as in Inferno's namespace(6):

```text
# notes, for each shell
mount wss://notes.example.com/files /n/notes
mount wss://notes.example.com/files '/n/this year' 2027
bind /home/me/text /n/text
bind -a /home/me/bin /n/bin
```

Each path begins with `/`. A word with a blank stands in `'…'`, and `#`
begins a comment. If a line fails, the shell says so and goes on.
A `mount` line here does not connect, so the program that serves can
start later. It does if its `PATH` is in another mount or the shell
starts below `PATH`. A `bind` of a directory in a mount connects at the
start of each shell.

A shell that gets names from the program that started it does not read
the file. So `(unmount /n/notes; cosmic sh -c 'ls /n')` does not have the
notes.

## jobs, signals and limits

`cmd &` runs a command in the background with no input. `$!` is a number
assigned by the shell, from 10000001 up, and never a process ID. `kill`
and `wait` accept `$!` and `%1`, but a program such as `/bin/kill` does
not.

`ps` and `kill` use the programs of `/prog` ([`cosmic.proc.srv`]) if the
shell has that directory, and those of the system if not. So with the
programs of another computer there, they list and end those:

```text
bind /n/mack/dev/machine/prog /prog   # with a machine of mack at /n/mack
ps
kill 4711
```

If that computer does not answer, both fail, because the same number can
be another program here. `unmount /prog` has them use this computer
again. `kill $$`, `kill -- -$$`, `kill 0` and `kill -- -1` always mean
programs of this computer.

At its end, a script waits for its jobs. A prompt ends its jobs on
exit. Ctrl-Z stops nothing.

A signal that ends a script ends its jobs too.

`exec program` has the program take the shell's place, with the shell's
process ID. So does the last program of a script with no `trap`. What
ends the one, such as `kill -9`, ends the other. The shell stays if a
job still runs, if it has to feed the program (a here-document, or input
that it read ahead), if a stream is a file of a mounted volume, or if it
has names of its own (`bind`). A `kill -9` of it then ends the program
too, except on macOS in a sandbox.

`trap` catches `EXIT`, `HUP`, `INT` and `TERM`, and refuses signals it
cannot catch, such as `USR1`. `trap '' HUP` applies to the shell, not to
the programs the shell starts.

`ulimit` sets limits on files, sizes, processor time and processes. In a
subshell, these limits apply to the programs the subshell starts, not to
cosmic's own commands. In the first shell, they apply to cosmic's
commands too, and a command that exceeds `-f` or `-t` there ends the
shell.

## words for the agent

Once a model key is set ([`cosmic keys add`](agent.md)), the terminal
prompt also accepts plain words. Before you press Enter, the prompt sign
shows where the line goes: `$` is the shell, and `✦` is the agent.

```text
~ $ cat strs.csv
cat: strs.csv: No such file or directory
~ ✦ why did that fail?
```

Ctrl-T switches the sign, so Enter then gives the line to the other one.
A command goes to the shell, including a mistyped command such as
`gti status`. A sentence that starts with a command name, such as
`find the files that changed`, goes to the agent. Because the rule
guesses, check the sign.

Plain words run `cosmic agent ask`, with its sandbox and its cost. Each
shell keeps one session across prompts. Run `cosmic agent model haiku`
to switch to another model. Each prompt also sends the commands you
typed since the previous prompt and the exit status of each failed
command. It does not send their output. Do not type a key or password in
a command. Use `read -s` so the secret stays out of both the terminal
and the sent commands, as [below](#a-key-or-a-password).

Input pasted with a newline, input that arrives all at once, and
continuation lines go to the shell. `set -o nowords` or
`cosmic sh -o nowords` restricts the prompt to commands.

## commands served as files

`os` runs a command through the files of [`cosmic.child.srv`],
as in Inferno. A program must serve them at `/cmd`, or at the directory
that `-m` names. They can be those of another computer
([`Directory.mount`]). In a `cosmic machine`, `mount /dev/machine/cmd /cmd`
has its own there.

```text
os uname -a
os -d /src make 2>errors | tail
os -m /n/pi/cmd uptime
```

Input, output and errors go through, and the status is that of the
command, or 128 and the number of the signal that ended it. If the
command cannot start, the status is 126, or 127 if there is no such
command or no directory of `-d`. Ctrl-C ends the command.

The command has the environment of the program that serves it, and
starts in the directory of that program unless `-d` names another one.

The words go as they are, with no shell there: write
`os sh -c 'ls | wc -l'` for one. `os cosmic` runs the cosmic of the
program that serves the commands. The command has no terminal, so an
editor does not work.

`os` reads its input even if the command does not. In a loop such as
`while read name`, use `os -n`, which leaves the input to the loop.

## a key or a password

`read -s` reads a line and shows nothing of it, so a secret is neither in the
terminal's text nor in the history:

```text
read -s -p 'Token: ' TOKEN; export TOKEN
```

An exported variable goes to every program you start from that shell,
including an agent. Run `unset TOKEN` to stop sharing it. For one
program alone, leave `export` out and write `TOKEN="$TOKEN" program`. A
terminal accepts at most 4095 bytes per line (1024 on macOS). A Teal
program reads a secret directly with [`Terminal.secret`].

## what a command does not do

A command refuses unknown options, and `help NAME` lists the options it
supports. Some commands differ from GNU:

- `find -execdir` takes one file at a time, not `+`;
- `tar` packs a file with two names twice;
- `read` has no time limit;
- `touch -h` does not reach a link.

## in a web page

A cosmic program built as WebAssembly has the same shell. When the
page's environment lacks a feature, the command reports it: files have
no links or owners, there is no `umask`, and `free` has nothing to
read. As elsewhere, `kill 2` ends the program 2, and `kill %2` the job.

[`cosmic.child.srv`]: ../../cosmic/child/srv.tl
[`cosmic.directory`]: ../../cosmic/directory.tl
[`cosmic.proc.srv`]: ../../cosmic/proc/srv.tl
[`Directory.bind`]: ../../cosmic/directory.tl
[`Directory.mount`]: ../../cosmic/directory.tl
[`Terminal.secret`]: ../../cosmic/terminal.tl
