--- `cosmic sandbox [options] [--] program [args...]` runs a program and everything it starts under only the
--- permissions that the options grant. The options control the paths the program reads, runs, writes and creates, the
--- system calls it makes, the environment it sees and the resources it spends. What is not granted does not work. If
--- this host cannot enforce the whole policy, nothing runs. The start fails and names what is missing.
---
--- The program is the first word that is not an option, or the word after `--`. Every word after the program is an
--- argument to the program, even if it looks like an option. Cosmic looks up the program on the PATH. By default, the
--- start grants only the program and its loader to run. `--system` grants the libraries and files that host programs
--- read. `--programs` lets the program run host programs in their own processes (such as a shell's commands), and
--- promises `fork` too.
---
---     cosmic sandbox --system --grant . -- ls -l
---     cosmic sandbox --system --programs --grant . -- sh -c 'ls | wc -l'
---     cosmic sandbox --system --programs --grant .:rwxc --tmp --isolate file -- make
---
--- Each option is one field of the policy, and each number is a whole number. `cosmic docs cosmic.sandbox` lists the
--- policy's fields.
---
--- Paths:
---
--- - `--grant PATH:LETTERS` grants a path permissions from `rwxcu` in that order, each at most once
---   (`--grant .:rwxc`). `--grant PATH` grants `r`. Cosmic reads the letters after the last colon, so a path
---   containing a colon still works (`--grant a:b:r`). `cosmic agent --grant` reads a grant the same way.
--- - `--cap PATH:LETTERS` holds every other grant at the path and beneath it to `r` or `rx` (`--cap .git`).
--- - A path is relative to the working directory and must exist. `--cwd` sets the working directory, as if you ran
---   `cd` there first. Without `--cwd`, the working directory is this process's own.
--- - Paths and `--set-env` values must be UTF-8, because they are written as JSON.
---
--- Running cosmic in a sandbox:
---
--- Cosmic runs its core directly, past its launcher, with no grant on its own file. It needs no shell, cache or
--- promise to start, and no `--system` unless what it runs needs one. When this process is root, the program's user
--- runs a copy of the core that every user can run, created once in /run/cosmic-sandbox-cores.
---
---     cosmic sandbox --grant . -- cosmic run.tl IN OUT
---
--- A file runs as `--standalone` (COSMIC_STANDALONE=1). A grant to read the file is enough, and no build directory is
--- written, because another run's user would own it. In that mode, the file may require only `cosmic.*` modules.
--- `--set-env COSMIC_STANDALONE=0` builds the tree around the file instead. That finds the tree's own modules and
--- needs a grant to write the build directory.
---
--- A sealed database of modules:
---
--- `--database`, `--modules` and `--closure` run this program on a database that holds only the modules it may load.
--- A `require` of any other module fails, and no part of this program's own file is read or granted. You may name
--- this program (`cosmic`) or omit it. The words after it are the main's arguments.
---
--- - `--database PATH` runs a file that [`Store.seal`] wrote. Its main runs.
--- - `--modules a,b,...` seals only the named modules from this program's own store, without following requires. The
---   first module is the main: it returns a function that receives the arguments and returns the status. The other
---   modules are the ones the main may load.
--- - `--closure` runs a script, or a folder's `main.tl`, given as the program's first argument. It compiles the script
---   here, as a file run does, and seals it as the main. The database also includes every `cosmic.*` module that the
---   script requires by literal name, and any modules that those require.
---
---     cosmic sandbox --closure -- cosmic run.tl IN OUT
---
--- For `--closure`, `pcall(require, "<name>")` is followed like `require`, so a name that no store holds is refused
--- there too. A name computed at run time is refused when the script is compiled. A `require` of a module outside
--- this program's store (a project module beside the script) is refused before anything starts.
---
--- The three options exclude each other, because each one names the database. `--system` fails the start when this
--- program is installed under a directory that `--system` grants. The database is written to a per-run directory that
--- the program's user can search, and is removed when the run ends. A command line that these options refuse, or a
--- module that no store holds, exits 2. A missing `--database` file, a script that cannot be read or compiled, or a
--- seal that cannot be written exits 125.
---
--- The network:
---
--- `--connect HOST:PORT` grants a host and port, and may be repeated. `--network` grants every host and port, as
--- `--connect '*:*'` does. The start runs a relay that connects the program to the network. On Linux, the relay runs
--- in the program's own network. On macOS, it runs on the host's loopback, behind a token drawn for the run. The
--- proxy variables (`HTTPS_PROXY`, `ALL_PROXY` and the others) tell the program about the relay and carry the token.
--- A program that uses the proxy variables reaches only the granted hosts. The relay resolves the granted host names,
--- never the program. A program that ignores the proxy variables reaches nothing.
---
--- The relay writes one line to this process's standard error for each connection that it allows or refuses. A
--- refusal names the option that would allow the connection (`not granted: --connect api.github.com:443`). When this
--- process's `https_proxy` is set, the relay connects through it and says so once when it starts.
---
--- `--credential NAME@HOST` lets the program use a secret that it never holds. NAME is a variable in this process's
--- environment. The program's own NAME is a placeholder. The program sends its requests to `https://HOST` as it
--- always does. The relay reads each request, sends it over TLS to HOST, and replaces the placeholder with the secret
--- in an `Authorization`, `X-Api-Key` or `X-Goog-Api-Key` header. No other host gets the secret, and `--connect` is not needed. Name a
--- host that does not show the credentials it is sent. The relay hides a whole secret in a reply, not a part of one.
---
--- All requests to HOST go this way, even when `--connect HOST:443` is given. They are HTTP/1.1, downloads do not
--- resume, and there is no WebSocket.
---
---     cosmic sandbox --system --credential GH_TOKEN@api.github.com -- \
---       gh api user
---
--- To read the requests, the relay ends the program's TLS with a certificate made for this run and these hosts alone.
--- To make the program trust it, the run puts the certificate in a file named in `SSL_CERT_FILE`, `CURL_CA_BUNDLE`,
--- `GIT_SSL_CAINFO`, `NODE_EXTRA_CA_CERTS` and `REQUESTS_CA_BUNDLE`. The file also holds the usual roots, those from
--- this process's `SSL_CERT_FILE`, and those from any other of these variables that `--env` passes on. If `--set-env`
--- sets one of these variables, that value stays, and a program that reads it cannot reach HOST by `https://`. gh,
--- curl, git, npm, pip and node read one of these variables. A Go program on macOS, including gh, reads none of them
--- and fails with a certificate error. A program that cannot be told what to trust can send `http://HOST`. The relay
--- sends that over TLS too.
---
--- `--connect` also takes nodes of a tailnet: `tag:db:5432`, `user:will@example.com:*`. Tailscale on this machine
--- says which nodes those are, and the machine's network carries the connections. With `--tailnet-node DIR`, this run
--- is a node of the tailnet itself and needs no Tailscale on the machine. Connections to the tailnet's nodes go
--- through this node, including connections to a node's name (`db.tail1234.ts.net:5432`). All other connections still
--- use the machine's network. The program gets neither the node's keys nor a way into the tailnet past the hosts you
--- grant.
---
---     cosmic sandbox --tailnet-node ~/.local/share/db-node --connect tag:db:5432 -- cosmic report.tl
---
--- - `DIR` keeps the node's keys and is created if missing. Use one directory per program. Only one run at a time may
---   use `DIR`, and the start fails if any grant reaches `DIR`, including a grant from `--system`.
--- - The first run signs the node in with the key in `TS_AUTHKEY`, with the one that
---   `cosmic agent key controlplane.tailscale.com` keeps, or at a URL that it prints and waits for. Later
---   runs need neither until the node's key expires. Anything the node prints while the program has the terminal
---   appears after the run, including why it could not reach a node.
--- - The program starts once the node is up. `--timeout` counts from there.
--- - `--explain` starts no node, so it does not take this option.
---
--- `cosmic sandbox connect HOST PORT`, with `connect` as the first word after `sandbox`, is not a sandbox. It is the
--- relay's client for a program that reaches a host through a command, such as ssh's ProxyCommand. Inside a sandbox
--- with `--connect`, it asks the relay (`ALL_PROXY` must name the relay) for HOST and PORT, and copies its standard
--- input and output to the connection. When the relay refuses, it exits 5 and says what the relay's reply means. ssh
--- runs `cosmic sandbox connect` as its own program. The sandbox also needs `--system` (for ssh, its libraries and a
--- shell for the ProxyCommand) and `--promise fork`. Give it a `--grant` with `rx` on this program's file, which the
--- shell runs. Also pass `--env PATH` so the shell finds `cosmic`, or give `cosmic`'s absolute path in the
--- ProxyCommand:
---
---     cosmic sandbox --system --grant "$(command -v cosmic)":rx --env PATH --promise fork --grant ~/.ssh \
---       --connect github.com:22 -- ssh -o ProxyCommand='cosmic sandbox connect %h %p' git@github.com
---
--- To run a program that is named `connect`, put it after `--`: `cosmic sandbox -- connect`.
---
--- What holds it:
---
--- `--explain` prints the kernel layers that would hold the program, read from the plan handed to the spawn, and
--- starts nothing ([`Child.layers`]). It prints one line for each:
---
--- - the first Landlock ruleset's grants with their letters (`landlock`), including the start's own `rx` on the
---   program or this program's core
--- - the ruleset a cosmic program's core applies to itself at boot (`boot`), from the policy alone
--- - the system calls allowed beyond the basics
--- - whether execve is refused (no `x` in the last ruleset)
--- - the socket families, the namespaces and its own root, the relay's hosts, the declared loopback addresses, and
---   the rlimits
---
--- `--explain` checks the policy and the program as a start does, but not what a start checks at the spawn itself
--- (the descriptors handed over, the relay's start, and the kernel's support). A start may still fail where
--- `--explain` succeeds. It exits 0 on success, 2 for a refused command line or policy, and 125 for a start that
--- would be refused or on macOS (where a Seatbelt profile holds the program).
---
---     cosmic sandbox --explain --system --grant . -- ls -l
---
--- The user, the streams and the terminal:
---
--- `--user` gives the user and group that the program runs as, by number. The group is the user's number unless you
--- give one. Only a root caller can choose a user. With `--user`, the program runs as that same user each time
--- instead of a fresh one per run. Any other caller may name only itself.
---
--- The program gets this program's standard streams, some of them relayed as described below. It gets no other
--- descriptor except those that `--fd` names.
---
--- A standard stream opened for append (`>> log`) is relayed, so the program can add to the log but cannot empty or
--- overwrite it. `--fd` refuses such a file. The program can empty and overwrite a file opened for writing in another
--- way (`> out.txt`).
---
--- On Linux, a standard stream that is a pipe is also relayed. The program cannot open the pipe's other end to read
--- what others write to it or to write to its readers. The relay reads ahead of the program, so the next reader of
--- the same pipe misses what was read. In a loop that reads its lines from a pipe, start the program with
--- `</dev/null`. A pipe that `--fd` names is not relayed, so pass one that no other process shares.
---
--- A process that the program leaves behind with a relayed output keeps `cosmic sandbox` from returning until
--- `--timeout` expires (at least one second) or a signal ends it. A run whose output still waits for a slow reader at
--- that time exits 124, as a program that ran past the timeout does.
---
--- Each standard stream that is a terminal is given to the program as its own pty (other files work as described
--- above):
---
--- - What the program writes reaches the terminal as text and as the sequences that draw a screen (colors, cursor
---   movement, erasing, the alternate screen). Title, clipboard and other control sequences do not reach the
---   terminal.
--- - `cosmic sandbox` replies to the program's terminal queries itself.
--- - The window's size, SIGHUP, SIGINT and SIGTERM are passed on.
--- - The terminal is restored when the program ends.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run a program held to what you grant it",
  usage = "[options] [--] <program> [args...]",
  examples = {
    { line = "--system --grant . -- ls -l", about = "run ls, able to read this directory and what a host program needs" },
    { line = "--grant . -- cosmic convert.tl", about = "run your script the same way" },
  },
  spec = {
    ["--grant"] = { value = "path[:rwxcu]", about = "grant a path these letters in order (default: r)" },
    ["--cap"] = { value = "path[:rx]", about = "cap other grants to r (default) or rx at a path and beneath it" },
    ["--system"] = { about = "grant the libraries and files host programs read" },
    ["--programs"] = { about = "allow running host programs, as a shell does (promises fork)" },
    ["--database"] = { value = "path", about = "run this program on a sealed database: only its modules load",
      dash = "input" },
    ["--modules"] = { value = "a,b,...", about = "seal these modules (first is main) and run on them" },
    ["--closure"] = { about = "seal a script and the modules it requires, then run it" },
    ["--isolate"] = { value = "file|proc", about = "give the program its own root (file) or process space (proc)" },
    ["--promise"] = { value = "name", about = "allow a system call: fork, jit, fattr, nest or setid" },
    ["--network"] = { about = "allow reaching any host through the relay, like --connect '*:*'" },
    ["--connect"] = { value = "host:port", about = "allow reaching this host through a relay (Linux only)" },
    ["--credential"] = { value = "name@host", about = "use this variable's secret at one host, unseen" },
    ["--tailnet-node"] = { value = "dir", about = "reach --connect targets on a tailnet as a node, using keys in this directory" },
    ["--loopback"] = { value = "addr", about = "set a 127/8 address the program uses in its own network" },
    ["--env"] = { value = "name", about = "pass this variable through from the environment" },
    ["--set-env"] = { value = "name=value", about = "set this variable" },
    ["--tmp"] = { about = "give the program a fresh temporary directory in TMPDIR" },
    ["--whole"] = { about = "refuse to start where this kernel's Landlock cannot hold a socket handed in" },
    ["--open-files"] = { value = "n", about = "limit open file descriptors per process", integer = { min = 1 } },
    ["--file-bytes"] = { value = "n", about = "limit bytes a process may write to one file", integer = { min = 0 } },
    ["--cpu-seconds"] = { value = "n", about = "limit CPU seconds per process", integer = { min = 1 } },
    ["--processes"] = { value = "n", about = "limit total processes and threads in the sandbox",
      integer = { min = 1 } },
    ["--tmp-bytes"] = { value = "n", about = "limit the size of the /tmp created by --tmp with --isolate file",
      integer = { min = 1 } },
    ["--memory-bytes"] = { value = "n", about = "limit total memory for the sandbox (Linux, where cgroups are available)",
      integer = { min = 1 } },
    ["--cpu-percent"] = { value = "n", about = "limit total CPU time for the sandbox (100 is one full processor)",
      integer = { min = 1 } },
    ["--user"] = { value = "uid[:gid]", about = "run as this user and group (requires root)" },
    ["--fd"] = { value = "n", about = "pass descriptor n with the same number (0 to 2 are always its own)",
      integer = { min = 3, max = 255 } },
    -- At most a year, well inside what a start accepts.
    ["--timeout"] = { value = "seconds", about = "stop the program after this many whole seconds",
      integer = { min = 1, max = 31536000 } },
    ["--cwd"] = { value = "dir", about = "start in this directory, resolving relative paths from it" },
    ["--explain"] = { about = "print the kernel layers the options give, and run nothing" },
  },
}

return command
