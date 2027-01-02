--- The page on the language of Inferno's shell, for `cosmic sh --inferno --help` and `help` at its prompt.
--- @tree

local record Page
  text: string
end

Page.text = [==[
cosmic sh --inferno [-i] [-e] [-x] [-c <commands> | <file>|-] [args]
  -c  run these commands          -e  end at the first that fails
  -i  print the prompt anyway     -x  print each before it runs

The language is that of sh in Inferno. It is near rc of Plan 9, but its
control flow is commands that take blocks. The commands are those of
`cosmic sh`: ls, grep, sed and the rest.

Values
  x=(a 'b c')      a list of two words; x:=v is local to the block
  $x  $#x  $"x     its words, their count, all of them as one word
  ${hd $x}  ${tl $x}  ${index 2 $x}      first, all but the first, second
  $*  $#*  $1      the arguments, their count, the first
  $dir/$name  $x.md  a^$x                ^ joins; it is often not needed
  A word of a variable is never cut again, so $x needs no quotes.
  Only '...' quotes, and '' in it is one quote: 'it''s'. A word that has
  = or " in it needs quotes: echo 'a=1' '"hi"'

Output of commands
  `{cmd}           its words, cut at the characters of $ifs
  "{cmd}           one word, with its last newline
  ${split '
  ' "{cmd}}        its lines
  getlines {echo $line} < file           runs the block for each line

Blocks begin on the line of their command, as a newline ends a command.
  if {~ $x '*.md'} {
      echo text
  } {~ $x a b} {
      echo a or b
  } {
      echo other
  }
  for i in $x {cmds}    while {cond} {cmds}    ! {cond}    a && b || c
  fn name {echo $1}     subfn name {result=$1}, then ${name x}
  ~ $x pattern...       whether $x matches one; quote a pattern with *
  ftest -f file         also -d for a directory, -e for either
  There is no else, elif, switch, case, then, do, $( ) or heredoc.

Faults
  $status is empty after success. raise name ends what runs, up to
  rescue name {echo caught $exception} {cmds}
  raise break and raise continue act on the loop.

Redirection
  > >> < |    >[2] file    >[2=1]    >[1=2] writes to standard error
  > /dev/null >[2=1] drops both    <{cmd} is a file with its output

Names of directories
  bind src dst     has directory src at dst too; bind dir / is a new root
  bind -b src dst  has the names of both, src's first; -a has them last
  bind -bc src dst also makes new files in src
  mount addr path [part]
                   has the files of a service there; addr is the path of
                   its socket, or tcp://HOST:PORT, ws://... or wss://...
  mount -l addr path
                   the same, before the service runs (later)
  unmount path     takes what is mounted there
  ns               lists what is bound and mounted, as such commands
  @{pctl forkns; bind a b; cmd}          for these commands alone
  Each shell begins with the bind, mount and unmount lines of the file
  ~/.config/cosmic/namespace; a mount typed here ends with this shell.

Numbers: the operator is last.
  n=${expr $n 1 +}     + - x / %    '>' '<' '>=' '<=' '==' '!='
  ${expr 1 9 seq}      the numbers from 1 to 9
  if {ntest ${expr $n 3 '>'}} {echo more than 3}
Text
  ${join , $x}  ${split , $s}  ${len $s}  ${toupper $s}  ${slice 0 3 $s}
]==]

return Page
