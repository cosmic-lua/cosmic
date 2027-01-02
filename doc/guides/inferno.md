# the shell of Inferno

`cosmic sh --inferno` runs the shell of Inferno, the system that Bell
Labs made after Plan 9. There its name is `sh`. It is close to `rc`, but
its control flow is made of commands that take blocks. It uses the
commands of [`cosmic sh`](shell.md), so `ls`, `grep` and `sed` are the
same in both. `--inferno` stands first, and the options after it are
those of this shell.

`cosmic sh --inferno --help` is a page on the language, short enough for
an agent, and `help` at the prompt prints it too.

```text
cosmic sh --inferno                      a prompt
cosmic sh --inferno -c 'echo $*' a b     one line, with words for it
cosmic sh --inferno build all            a file, with a word for it
cosmic sh --inferno < build              the input
```

`-e` ends the script at the first command that fails, and `-x` prints
each command before it runs.

## values

A variable is a list of words, and a word is never cut again. So a
variable needs no quotes, also where a file name has a space.

```text
files=(a.md 'my notes.md')
echo $#files                    2
echo ${hd $files}               a.md
echo ${index 2 $files}          my notes.md
echo $files^.bak                a.md.bak my notes.md.bak
echo $"files                    all as one word
```

Only `'` quotes, and `''` in a quoted word is one quote. A word with
`=` or `"` in it needs quotes. `^` joins two words; it is not needed in
`$dir/$name`. `x=v` sets a variable, and `x:=v` makes one for the block
alone. `$*` is the list of arguments and `$1` the first.

`` `{ls} `` is the output of a block as a list, cut at the characters of
`$ifs`. `"{ls}` is the output as one word. `<{ls}` is a file to read the
output from.

## blocks

A block is a value. A command can take it as an argument, and it runs
where a command stands:

```text
if {~ $name '*.md'} {
    echo text
} {~ $name '*.png' '*.jpg'} {
    echo image
} {
    echo other
}
for f in *.md { wc -l $f }
while {! {~ $n 0}} { n=${expr $n 1 -} }
getlines { echo '<'^$line^'>' } < notes.md
fn twice { $*; $* }
twice echo hi
```

`~` holds where its first word matches one of the patterns after it.
`ftest -f FILE`, `ftest -d FILE` and `ftest -e FILE` ask about a file.

## names of directories

`bind SOURCE TARGET` has a directory at a second name, `mount ADDRESS PATH` has
the files that a program serves (`mount ADDRESS PATH PART` has one
directory of them), and `unmount PATH` takes what is mounted
at a path. `bind -b` and `bind -a` put `SOURCE` before or
after what is at `TARGET`, and `-c` has new files made in it. A bind on `/`
makes a new root. They are those of [`cosmic sh`](shell.md). After `pctl forkns`, an `@{}` changes
names and its directory for itself alone:

```text
@{pctl forkns; unmount /n/laptop; cosmic program.tl}
@{
    pctl forkns
    bind /mnt/acme /tmp/ns/mnt/acme
    bind /tmp/ns /
    cosmic program.tl
}
```

Each shell begins with the names in the file
[`~/.config/cosmic/namespace`](shell.md#names-for-every-shell).

## faults

`$status` is empty after success, and otherwise says what went wrong. A
program that exits with 3 gives `3`. `raise NAME` ends what runs, up to
the `rescue` that names it:

```text
rescue 'no *' {echo no luck: $exception} {
    ftest -f notes || raise 'no notes'
    cat notes
}
```

`raise break` ends a loop and `raise continue` starts its next turn. A
script ends with 1 at an exception that nothing rescues.

## variables of programs

Each variable goes to the programs that the script starts, unless `:=`
made it. A list goes as its words with quotes, so another
`cosmic sh --inferno` reads the same list. A function goes along too,
under a name such as `fn-twice`. A `/bin/sh` that is `dash`, as on
Debian, drops such names, so a function does not arrive through one. The
file `cosmic` begins as a script of `/bin/sh`: start it by its bare
name, and not by its path, to pass functions on.
`$path` is the list in `PATH`, and `$home` is `HOME`.

## the prompt

The prompt runs `$home/lib/profile` before its first line. `$prompt` is
a list: the text before a command, `; ` where it is not set, and the
text before a line that goes on. Tab completes commands, `$` names and
files. An exception ends the line and not the shell; `exit` ends the
shell. Plain words for an agent work only at the prompt of `cosmic sh`.

## what differs from Inferno

- `std`, `expr` and `string` are always loaded. `load` accepts their
  names, and there are no other modules.
- `x:=v` does not go to programs. In Inferno it does.
- `rescue` reads its pattern: a name, or its start before a `*`. In
  Inferno it takes every exception.
- `!` and `not` of `expr` give 1 for 0 and 0 for the rest.
- An empty command beside `&&`, `||` or `|`, and `$(`, are errors.
- `*` leaves out names that begin with `.`.
- `>{cmd}` waits for the end of its block.
- After `bind -b` or `bind -a` without `-c`, new files are made in the
  directory that was there. In Inferno they are refused.
- `mount` takes one option, `-l`, which does not connect yet. It takes
  the place of what was there. Its address is the path of a socket, or a
  URL: `tcp://HOST:PORT` for `tcp!HOST!PORT`, `ws://` or `wss://`.
- `unmount` takes all that is at a path. It does not take one directory
  out of several.
- A part of a pipeline and a command with `&` have names of their own
  from the start, without `pctl forkns`. `pctl` has no other word.
- `${pipe}` and `unload` are not there.
- An exception that nothing rescues prints a message.
