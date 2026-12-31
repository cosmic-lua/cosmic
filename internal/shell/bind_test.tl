--- Holds `bind` and `unmount`, and that each part of a shell has mounts of its own.

local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")

Test.policy({ profiles = { "system" } })

local function test_a_directory_has_another_name()
  Transcript.holds([==[
$ mkdir a b; echo in > a/f; bind a b; cat b/f; echo more > b/g; ls a; unmount b; ls b; ls a
in
f
g
f
g
$ mkdir a; echo in > a/f; bind a new/deep; cat new/deep/f; ls new; (cd new/deep; pwd; pwd -P; cat f); find new; echo new/deep/*; [ -f new/deep/f ] && echo yes
in
deep
DIR/new/deep
DIR/new/deep
in
new
new/deep
new/deep/f
new/deep/f
yes
$ bind; bind a; bind a b c; bind nope b; echo x > f; bind f b; unmount b; unmount /; unmount
]==], "")
end

local function test_a_part_of_a_shell_changes_its_own()
  Transcript.holds([==[
$ mkdir a b; echo in > a/f; (bind a b; ls b); ls b; bind a b | cat; ls b; bind a b & wait; ls b; { bind a b; }; ls b; (unmount b; ls b); ls b
f
f
f
$ mkdir a b; echo in > a/f; bind a b; ls b | cat; echo $(ls b); f() { ls b; }; f; sh -c 'ls b; unmount b; ls b'; ls b; cosmic sh -c 'ls b; pwd'; echo b | xargs ls; for i in 1 2; do cat b/f; done < b/f
f
f
f
f
f
f
DIR
f
in
in
]==], "")
end

local function test_a_new_root_keeps_only_some()
  Transcript.holds([==[
$ mkdir a b; echo one > a/f; (bind a r/n/a; bind /tmp r/tmp; bind r /; pwd; ls /; cat /n/a/f; cat DIR/a/f; cd n/a; pwd; ls ../..; [ -e /etc ] || echo none; cosmic sh -c 'pwd; ls / /n; cat f; ls /usr'); pwd; ls
]==], "")
end
