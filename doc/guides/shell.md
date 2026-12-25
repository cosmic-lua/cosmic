# a shell in cosmic

`cosmic sh` is a shell with its commands in it. `ls`, `grep`, `sed`,
`awk`, `tar` and about 120 others are part of cosmic, so a script that
uses them runs the same on every machine, also where none of them is
installed.

```text
cosmic sh                       a prompt
cosmic sh -c 'ls | wc -l'       one line
cosmic sh build.sh all          a file, with a word for it
```

At the prompt, `help` lists the commands and `help sort` describes one. At a
terminal its line has the keys of `cosmic repl`: the arrows move in it and bring
back the lines before, and Tab ends the name of a command or a file.

## which command runs

A name is looked up in this order:

1. a function or an alias of the script;
2. a command of the shell itself, such as `cd`, `read` or `test`;
3. one of cosmic's own commands, such as `ls`;
4. a program on `PATH`.

So `ls` is always cosmic's. A path runs the machine's: `/bin/ls`.
`type NAME` says which one a name is. `cosmic` in a script is the
binary that runs the shell. `git` is the machine's, or `cosmic git` where
there is none.

## the language

It is that of a POSIX shell: variables, quotes, `$(…)`, `$((…))`, globs,
pipes, `<`, `>`, `<<`, `&&`, `||`, `&`, `if`, `for`, `while`, `case`,
functions, `trap`, `set -e`, `set -u`. From bash it takes `[[ … ]]`, `<<<`,
`((…))`, `|&`, `&>`, `$'…'`, `${x/a/b}`, `${x:1:2}`, `+=`, `local` and
`set -o pipefail`.

It has no arrays, no `<(…)`, no `for ((…))` and no `{a,b}`. A script that uses
an array, `<(…)` or `for ((…))` is refused with a message. `{a,b}` stays as it is
written, as in other small shells.

Patterns of `grep`, `sed` and `awk` are matched in a time that grows only with
the text, and so a pattern cannot refer back to a group: `\(a\)\1`
is refused. Of the ways to match `a|ab`, the first is taken, not the longest.

## jobs, signals and limits

`cmd &` runs a command beside the shell. It has no input. `$!` is a number of the
shell's own, from 10000001 up, and never that of a process: `kill` and `wait`
take it, and so they take `%1`, but a program such as `/bin/kill` does not. At
its end a script waits for its jobs, and a prompt ends them. Ctrl-Z
stops nothing.

A signal that ends a script ends its jobs too.

`trap` catches `EXIT`, `HUP`, `INT` and `TERM`. It refuses the signals that it
cannot catch, such as `USR1`. `trap '' HUP` holds for the shell and not for the
programs that it starts.

`ulimit` sets the limits of files, sizes, processor time and processes. In a
subshell they hold for the programs that it starts, and not for cosmic's own
commands. In the first shell they hold for those too, and a command that goes past
`-f` or `-t` there ends the shell.

## what a command does not do

A command refuses an option that it does not have, and `help NAME` lists
those that it has. Some faces differ from the GNU ones:

- `find -execdir` takes one file at a time, not `+`;
- `tar` packs a file with two names twice;
- `read` has no time limit;
- `touch -h` does not reach a link.

## in a web page

A cosmic program built as WebAssembly has the same shell. What the page's
system does not have, a command says: files there have no links or owners,
there is no `umask`, and `ps` and `free` have nothing to read.
