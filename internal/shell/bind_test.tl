--- Holds `bind` and `unmount`, and that each part of a shell has mounts of its own.

local Run = require("internal.shell.inferno.run")
local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")
local type Shells = require("internal.shell.shell")

Test.policy({ profiles = { "system" } })

local INFERNO <const>: Transcript.Language = {
  name = "inferno",
  builtins = Run.builtins(),
  run = function(base: Shells.Shell, text: string): integer
    return Run.start(base, { text = text, args = {}, ends = false, prints = false, prompts = false })
  end,
}

local function test_a_directory_has_another_name()
  Transcript.holds([==[
$ mkdir a b; echo in > a/f; bind a b; cat b/f; echo more > b/g; ls a; unmount b; ls b; ls a
in
f
g
f
g
$ mkdir a; echo in > a/f; bind a new/deep; ls new; (cd new/deep; pwd; pwd -P; cat f); find new; echo new/deep/*; [ -f new/deep/f ] && echo yes; realpath new/deep/f; mv new/deep/f f; ls a; cat f
deep
DIR/new/deep
DIR/new/deep
in
new
new/deep
new/deep/f
new/deep/f
yes
DIR/new/deep/f
in
$ bind nope b
bind: nope at b: No such file or directory
[1]
$ echo x > f; bind f b
bind: f at b: Not a directory
[1]
$ unmount b
unmount: b: nothing is mounted there
[1]
$ unmount /
unmount: /: the root stays
[1]
$ bind a 2> /dev/null; echo $?; unmount 2> /dev/null; echo $?
2
2
$ mkdir a; bind a b; cd b; unmount .; pwd; echo $PWD
/
/
]==], "")
end

local function test_a_part_of_a_shell_changes_its_own()
  Transcript.holds([==[
$ mkdir a b; echo in > a/f; (bind a b; ls b); ls b; bind a b | cat; ls b; bind a b & wait; ls b; echo $(bind a b; ls b); ls b; { bind a b; }; ls b; (unmount b; ls b); ls b
f
f
f
f
$ mkdir a b; echo in > a/f; bind a b; ls b | cat; f() { ls b; }; f; sh -c 'ls b; unmount b; ls b'; ls b; echo b | xargs ls; (cd b; ls); cat < b/f; echo b/*
f
f
f
f
f
f
in
b/f
]==], "")
  Transcript.holds([==[
$ mkdir a b; echo in > a/f; @{pctl forkns; bind a b; cd b; ls}; pwd; echo $PWD; ls b; bind a b | cat; ls b; @{bind a b}; ls b; cat b/f; unmount b; ls b
f
DIR
DIR
f
in
$ pctl nodevs
inferno: usage: pctl forkns
inferno: `cosmic sh --inferno --help` describes the language
[1]
]==], "", INFERNO)
end

local function test_a_new_root_keeps_only_some()
  Transcript.holds([==[
$ mkdir a b; echo one > a/f; (bind a r/n/a; bind b r/b; bind r /; pwd; ls /; cat /n/a/f; cd n/a; pwd; ls ../..; ls DIR; echo two > /b/g; bind /n/a /; ls; unmount /n); pwd; cat b/g
/
b
n
one
/n/a
b
n
ls: DIR: No such file or directory
f
unmount: /n: nothing is mounted there
DIR
two
$ export A=1; bind /env r/env; bind r /; ls /; cat /env/A; ls env | grep -x A; cd /env; cat A; cat ../env/A; echo
env
1A
11
]==], "")
end
