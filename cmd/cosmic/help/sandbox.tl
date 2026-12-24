--- `cosmic sandbox [options] [--] program [args...]`: runs a program, and
--- everything it starts, held to what the options grant and nothing more:
--- the paths it reads, runs, writes and creates, the system calls it makes,
--- the environment it sees and the resources it spends. What is not granted
--- does not work. When this host cannot enforce the whole policy, nothing
--- runs: the start fails and names what is missing.
---
--- The program is the first word that is not an option, or the word after
--- `--`. Every word after the program is its own argument, also a word
--- that looks like an option. The program is found on the PATH. The
--- start grants the program and its loader to run, and nothing else:
--- `--system` grants the libraries and files a host's programs read,
--- and `--programs` lets the program run the host's programs in turn, each
--- in a process of its own (a shell's commands): it promises `fork` too.
---
---     cosmic sandbox --system --grant . -- ls -l
---     cosmic sandbox --system --programs --grant . -- sh -c 'ls | wc -l'
---     cosmic sandbox --system --programs --grant .:rwxc --tmp --isolate file -- make
---
--- Each option is one field of the policy, and each number is a whole
--- number. `cosmic docs cosmic.sandbox` lists the policy's fields.
---
--- Paths:
---
--- - `--grant PATH:LETTERS` grants a path the letters, from `rwxcu` in
---   that order, each once (`--grant .:rwxc`); `--grant PATH` grants it
---   `r`. The letters are those after the last colon, so a path that holds
---   a colon still takes them (`--grant a:b:r`). `cosmic agent --grant`
---   reads a grant the same way.
--- - `--cap PATH:LETTERS` holds every other grant at the path and beneath
---   it to `r` or `rx` (`--cap .git`).
--- - A path is relative to the working directory, and must exist. `--cwd`
---   names the working directory, as if you ran `cd` there first; without
---   it, the directory is this process's own.
--- - Paths and `--set-env` values must be UTF-8, because they are written
---   as JSON.
---
--- Running cosmic in a sandbox:
---
--- This program runs as its core directly, past its launcher, with no
--- grant of its file: it needs no shell, cache or promise to start, and
--- no `--system` unless what it runs needs one. When this
--- process is root, the program's user runs a copy of the core that every
--- user may run, made once in /run/cosmic-sandbox-cores.
---
---     cosmic sandbox --grant . -- cosmic run.tl IN OUT
---
--- A file that it runs is run as `--standalone` (COSMIC_STANDALONE=1). So
--- a grant to read the file is enough, and no build directory is written
--- (another run's user would own it). The file may then require only
--- `cosmic.*` modules. `--set-env COSMIC_STANDALONE=0` builds the tree
--- around the file instead: that finds the tree's own modules, and needs a
--- grant to write the build directory.
---
--- A sealed database of modules:
---
--- `--database`, `--modules` and `--closure` run this program on a
--- database that holds the modules it may load and no others. A `require`
--- of any other module fails, and no part of this program's own file is
--- read or granted. The program is this program (`cosmic`) or nothing,
--- which is the same, and the words after it are the main's arguments.
---
--- - `--database PATH` runs a file that [`Store.seal`] wrote. Its main is
---   what runs.
--- - `--modules a,b,...` seals exactly the names given, from this
---   program's own store, and follows no requires. The first name is the
---   main: a module that returns a function, which gets the arguments and
---   returns the status. The other names are what the main may load.
--- - `--closure` runs a script, given as the program's first argument. It
---   compiles the script here, as a file run does, and seals it as the
---   main with the `cosmic.*` modules that it requires by a literal name,
---   and the modules that those require.
---
---     cosmic sandbox --closure -- cosmic run.tl IN OUT
---
--- For `--closure`, a `pcall(require, "<name>")` is followed as a
--- `require` is, so a name that no store holds is refused there too. A
--- name computed at run time is refused when the script is compiled. A
--- `require` of a module outside this program's store (a project module
--- beside the script) is refused before anything starts.
---
--- The three options exclude each other, because each one names the
--- database. `--system` fails the start when
--- this program is installed under a directory that `--system` grants.
--- The database is written in a directory of the run's own, which the
--- program's user can search, and is removed when the run ends. A command
--- line that these options refuse, or a module that no store holds, exits
--- 2. A `--database` file that is not there, or a script that cannot be
--- read or compiled, exits 125, as a seal that cannot be written does.
---
--- The network:
---
--- `--connect HOST:PORT` grants a host and port, and may be repeated.
--- `--network` grants every host and port, as `--connect '*:*'` does.
--- A relay that the start runs connects the program to it: on Linux, in the program's own
--- network; on macOS, on the host's loopback, behind a token drawn for the
--- run. The proxy variables (`HTTPS_PROXY`, `ALL_PROXY` and the others)
--- tell the program about the relay, and carry the token. So a program
--- that uses them reaches exactly the granted hosts, and the relay
--- resolves the names it grants, never the program. A program that ignores them
--- reaches nothing.
---
--- The relay writes one line to this process's standard error for each
--- connection that it allows or refuses. A refusal names the option that
--- would allow it (`not granted: --connect api.github.com:443`). When this
--- process's `https_proxy` is set, the relay connects through it, and says
--- so once, when it starts.
---
--- `--credential NAME@HOST` lets the program use a secret that it never
--- holds. NAME is a variable of this process's environment. The program's
--- own NAME is a placeholder. The program sends its requests to
--- `https://HOST` as it always does. The relay reads each one, sends it
--- over TLS to HOST, and puts the secret in the placeholder's place, in an
--- `Authorization` or `X-Api-Key` header. No other host gets the secret,
--- and `--connect` is not needed. Name a host that does not show the
--- credentials it is sent: the relay hides a whole secret in a reply, not
--- a part of one.
---
--- All requests to HOST go this way, also where `--connect HOST:443` is
--- given: they are HTTP/1.1, no download resumes, and there is no
--- WebSocket.
---
---     cosmic sandbox --system --credential GH_TOKEN@api.github.com -- \
---       gh api user
---
--- To read the requests, the relay ends the program's TLS with a
--- certificate made for this run and these hosts alone. The program trusts
--- it by a file that the run names in `SSL_CERT_FILE`, `CURL_CA_BUNDLE`,
--- `GIT_SSL_CAINFO`, `NODE_EXTRA_CA_CERTS` and `REQUESTS_CA_BUNDLE`. The
--- file also holds the usual roots, and those of this process's
--- `SSL_CERT_FILE`, and of each other of these that `--env` passes on. A
--- value that `--set-env` gives one of them stays, and a program that reads
--- it cannot reach HOST by `https://`. gh, curl, git, npm, pip and node read one of these. A
--- Go program on macOS, gh among them, reads none, and fails with a
--- certificate error. A program that cannot be told what to trust can send
--- `http://HOST`: the relay sends that over TLS too.
---
--- `--connect` also takes nodes of a tailnet: `tag:db:5432`,
--- `user:will@example.com:*`. Tailscale on this machine says which nodes
--- those are, and the machine's network carries the connections. With
--- `--tailnet-node DIR`, this run is a node of the tailnet itself, and
--- needs no Tailscale on the machine: the connections to the tailnet's
--- nodes go through it, those to a node's name (`db.tail1234.ts.net:5432`) too. All
--- others still go by the machine's network. The program gets neither the
--- node's keys nor a way into the tailnet past the hosts you grant.
---
---     cosmic sandbox --tailnet-node ~/.local/share/db-node --connect tag:db:5432 -- cosmic report.tl
---
--- - `DIR` keeps the node's keys, and is made where it is missing. Use one
---   directory for each program: one run at a time may use it, and the
---   start fails where a grant reaches it, one of `--system` too.
--- - The first run signs the node in: with the key in `TS_AUTHKEY`, or at a
---   URL that it prints and waits for. Later runs need neither
---   until the node's key expires. What the
---   node says while the program has the terminal is printed after the run,
---   why it could not reach a node among it.
--- - The program starts once the node is up. `--timeout` counts from there.
--- - `--explain` starts no node, so it does not take this option.
---
--- `cosmic sandbox connect HOST PORT`, with `connect` as the first word
--- after `sandbox`, is not a sandbox. It is the relay's client, for a
--- program that takes a command to reach a host through, such as ssh's
--- ProxyCommand. Inside a sandbox with `--connect`, it asks the relay
--- (`ALL_PROXY` must name the relay) for HOST and PORT, and copies its
--- standard input and output to the connection. When the relay refuses,
--- it exits 5 and says what the relay's reply means. ssh runs it as a
--- program of its own, so the sandbox also needs `--system` (for ssh, its
--- libraries and a shell for the ProxyCommand), `--promise fork`,
--- a `--grant` of this program's file with `rx`, which the shell runs, and `--env PATH`
--- so that the shell finds `cosmic` (or the ProxyCommand gives its absolute path):
---
---     cosmic sandbox --system --grant "$(command -v cosmic)":rx --env PATH --promise fork --grant ~/.ssh \
---       --connect github.com:22 -- ssh -o ProxyCommand='cosmic sandbox connect %h %p' git@github.com
---
--- To run a program that is named `connect`, put it after `--`:
--- `cosmic sandbox -- connect`.
---
--- What holds it:
---
--- `--explain` prints the kernel layers the start would hold the program
--- to, read from the plan the start hands its spawn, and starts nothing
--- ([`Child.layers`]). A line each: the first Landlock ruleset's grants
--- with their letters (`landlock`), the start's own `rx` on the program or
--- this program's core among them; the ruleset a cosmic program's core
--- applies to itself at boot (`boot`), the policy alone; the system calls
--- allowed beyond the basics; whether execve is refused (no `x` in the last
--- ruleset); the socket families, the namespaces and root of its own, the
--- relay's hosts, the declared loopback addresses and the rlimits. It
--- checks the policy and the program as a start does, but not what a start
--- checks at the spawn itself (the descriptors handed over, the relay's
--- start, the kernel's support), so a start may still fail where it
--- answers. It exits 0, 2 for a command line or policy it refuses, and 125
--- for a start that would be refused, or on macOS, where a Seatbelt profile
--- holds the program.
---
---     cosmic sandbox --explain --system --grant . -- ls -l
---
--- The user, the streams and the terminal:
---
--- `--user` gives the user and group that the program runs as, by number.
--- The group is the user's number unless you give one. Only a root caller
--- chooses a user, and gets the same one each run, instead of a fresh one
--- of its own for each run. Any other caller may name only itself.
---
--- The program gets this program's standard streams, some of them
--- relayed, as said below. It gets no other descriptor except those that
--- `--fd` names.
---
--- A standard stream opened to append to (`>> log`) is relayed: the
--- program can add to the log, and cannot empty or overwrite it. `--fd`
--- refuses such a file. A file opened to write to in another way
--- (`> out.txt`) is the program's to empty and overwrite.
---
--- On Linux, a standard stream that is a pipe is relayed too: the program
--- cannot open the pipe's other end, to read what others write to it or to
--- write to its readers. The relay reads ahead of the program, so the next
--- reader of the same pipe misses what was read. In a loop that reads its
--- lines from a pipe, start the program with `</dev/null`. A pipe that
--- `--fd` names is not relayed: hand one that no other process shares.
---
--- A process that the program leaves behind with a relayed output keeps
--- `cosmic sandbox` from returning, until `--timeout` is over (a
--- second at least) or a signal ends it. A run whose output still waits
--- for a slow reader at that time exits 124, as one whose program ran on
--- does.
---
--- Each standard stream that is a terminal is given to the program as a terminal of
--- its own, a pty (any other file is as said above):
---
--- - What the program writes reaches the terminal as text and as the
---   sequences that draw a screen (colors, cursor movement, erasing, the
---   alternate screen). A title, clipboard or other control sequence does
---   not reach it.
--- - `cosmic sandbox` replies to its terminal queries itself.
--- - The window's size, SIGHUP, SIGINT and SIGTERM are passed on.
--- - This terminal is put back as it was when the program ends.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run a program held to what you grant it",
  usage = "[options] [--] <program> [args...]",
  examples = {
    { line = "--system --grant . -- ls -l", about = "run ls, able to read this directory and what a host program needs" },
    { line = "--grant . -- cosmic convert.tl", about = "run a script of yours the same way" },
  },
  spec = {
    ["--grant"] = { value = "path[:rwxcu]", about = "grant a path these letters, in that order; r alone where none" },
    ["--cap"] = { value = "path[:rx]", about = "hold the other grants to r (where none) or rx at a path and beneath it" },
    ["--system"] = { about = "the libraries and files a host's programs read" },
    ["--programs"] = { about = "run the host's programs from the program, as a shell does (promises fork)" },
    ["--database"] = { value = "path", about = "run this program on a sealed database: only its modules load",
      dash = "input" },
    ["--modules"] = { value = "a,b,...", about = "seal these modules (the first the main) and run on that" },
    ["--closure"] = { about = "seal a script and the modules it requires, and run it on that" },
    ["--isolate"] = { value = "file|proc", about = "a root of its own, or a process space of its own" },
    ["--promise"] = { value = "name", about = "a system call it may make: fork, jit, fattr, nest or setid" },
    ["--network"] = { about = "reach any host, through the relay, as --connect '*:*' does" },
    ["--connect"] = { value = "host:port", about = "a host it may reach, through a relay (Linux only)" },
    ["--credential"] = { value = "name@host", about = "use this variable's secret at one host, unseen" },
    ["--tailnet-node"] = { value = "dir", about = "reach the --connect targets of a tailnet as a node of it, its keys here" },
    ["--loopback"] = { value = "addr", about = "an address of 127/8 it uses in its own network" },
    ["--env"] = { value = "name", about = "pass this variable through from the environment" },
    ["--set-env"] = { value = "name=value", about = "set this variable" },
    ["--tmp"] = { about = "a fresh temporary directory of its own, named by TMPDIR" },
    ["--whole"] = { about = "refuse to start where this kernel's Landlock cannot hold a socket handed in" },
    ["--open-files"] = { value = "n", about = "the most descriptors a process holds open", integer = { min = 1 } },
    ["--file-bytes"] = { value = "n", about = "the most bytes a process writes to one file", integer = { min = 0 } },
    ["--cpu-seconds"] = { value = "n", about = "the CPU seconds a process may spend", integer = { min = 1 } },
    ["--processes"] = { value = "n", about = "the most processes and threads of the whole sandbox",
      integer = { min = 1 } },
    ["--tmp-bytes"] = { value = "n", about = "the size of the /tmp of its own that --tmp makes with --isolate file",
      integer = { min = 1 } },
    ["--memory-bytes"] = { value = "n", about = "the most memory of the whole sandbox (Linux, where a cgroup may be made)",
      integer = { min = 1 } },
    ["--cpu-percent"] = { value = "n", about = "the most CPU time of the whole sandbox, 100 for one whole processor",
      integer = { min = 1 } },
    ["--user"] = { value = "uid[:gid]", about = "run it as this user and group (a root caller's choice)" },
    ["--fd"] = { value = "n", about = "hand it descriptor n, as the same number (0 to 2 are always its own)",
      integer = { min = 3, max = 255 } },
    -- At most a year, well inside what a start accepts.
    ["--timeout"] = { value = "seconds", about = "end it after this many whole seconds",
      integer = { min = 1, max = 31536000 } },
    ["--cwd"] = { value = "dir", about = "start it in this directory, which relative paths are taken from" },
    ["--explain"] = { about = "print the kernel layers the options give, and run nothing" },
  },
}

return command
