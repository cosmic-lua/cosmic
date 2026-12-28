--- `cosmic tailscale <status|whois|cert|ping|file> ...`: asks the
--- machine's own Tailscale node, through tailscaled's LocalAPI, with no
--- `tailscale` binary. A program asks the daemon with
--- [`cosmic.tailscale`].
---
--- `cosmic tailscale <proxy|browse|run|connect|forward|exec|machine> ...`,
--- below, needs no Tailscale on the machine: it joins a tailnet as a node
--- of its own.
---
--- Commands:
---
--- - `status` prints this node and each peer, one a line: its address,
---   MagicDNS name, owner or tags, OS, and how traffic reaches it. It
---   exits 1 when the node is not running.
--- - `whois <address|name>` prints the node that a tailnet address
---   belongs to, its user, and the capabilities that the policy's grants
---   give it here.
--- - `cert [domain]` writes the certificate of one of the node's names
---   (the first by default, as in `cosmic tailscale cert`) to
---   `<domain>.crt`, and its key to `<domain>.key` with mode 0600.
---   `--cert-file` and `--key-file` name other files (`-` for standard
---   output). `--min-validity 30d` makes the daemon first renew a
---   certificate that expires sooner.
--- - `ping <address|name>` prints the round trip and the path it took
---   (`--kind disco|ICMP|TSMP|peerapi`).
---
--- Taildrop (`file`):
---
--- - `file targets` lists the nodes that a file can go to.
--- - `file send <file|-> <target>` sends a file to a node by name,
---   address or stable id. `--name` renames it.
--- - `file list` lists the files that wait here.
--- - `file get <dir>` writes each waiting file into the directory and
---   drops it from the daemon. `--keep` leaves it there, and `--wait`
---   waits for a file. `--conflict skip|overwrite|rename` says what to
---   do when a name is already taken (default skip).
---
--- Other options:
---
--- - `--json` prints the daemon's reply as JSON for `status`, `whois` and `ping`, and as one JSON object per line for
---   `file targets` and `file list`.
--- - `--socket <path>`, after the command, names the daemon's socket for every command that asks the daemon.
---
--- `cosmic tailscale <up|down|logout|serve>` runs only in a terminal of the desktop ([`cmd.cosmic.help.desktop`]),
--- which is a node of its own:
---
--- - `up` joins a tailnet through a sign-in page, or with `--auth-key`. `--login-server` names a control server other
---   than Tailscale's, and `--control-key` gives its key when the page cannot read it there. With `--exit-node`,
---   sites are reached through that node, which sees each one. An agent's programs, and `git` with a GitHub token,
---   still use the browser's own connection. `--exit-node=` clears the exit node.
--- - `down` leaves the tailnet, and `up` brings the same machine back. `logout` erases the machine's key here. The
---   machine stays in the tailnet's own list.
--- - `serve on` lets the tailnet read the desktop's files over http. `serve off` stops serving, and `serve` prints
---   whether it is on or off.
---
--- `cosmic tailscale proxy [options]`: joins a tailnet as a node of its own, in this process, and serves a proxy into
--- it on the loopback. A machine with no Tailscale installed (no root, no TUN device, no route or DNS change) reaches
--- the tailnet's nodes and services through it. A program does the same with [`cosmic.net.router`].
---
--- The first run prints a URL to sign the node in. Open it and sign in as the user the tailnet should see. The node
--- keeps its keys in `--state`, so a later run needs no sign-in. `TS_AUTHKEY` signs it in with an auth key instead.
---
--- One port takes three protocols:
---
--- - HTTP CONNECT, for a browser or `curl -x http://127.0.0.1:1080` (`https://` URLs, and anything else over a
---   tunnel).
--- - Plain HTTP to an `http://` URL, one request on each connection.
--- - SOCKS5, for `curl --socks5-hostname 127.0.0.1:1080`, `ssh -o ProxyCommand='nc -X 5 -x 127.0.0.1:1080 %h %p'`,
---   and `ALL_PROXY=socks5h://127.0.0.1:1080`.
---
--- A target is a MagicDNS name (`wiki.example.ts.net`, or `wiki`), a Tailscale Service's name, or an address of the
--- tailnet. The proxy reaches nothing else and carries no internet traffic. To carry internet traffic, pass
--- `--exit-node` with a tailnet node that ran `tailscale set --advertise-exit-node` and was approved. Public hosts
--- are then reached through that node, which looks up their names and sees which they are. While that node is away,
--- public hosts are not reached. The PAC file then sends everything to the proxy except this machine and private
--- addresses. A program under a `run` that shares the node reaches public hosts the same way, and cannot reach them
--- once that proxy ends. A `run` that starts its own node has no exit node.
---
--- `--wireguard home.conf` brings up the WireGuard tunnel of that config too (`cosmic wireguard proxy` serves one
--- alone), and the single proxy reaches both. The tailnet keeps its own names and addresses. The tunnel takes the
--- names under the domains of the config's `DNS` line, the addresses in its `AllowedIPs`, and any other name that its
--- `DNS` servers resolve to one of those addresses. Those `DNS` servers are asked for every name that the tailnet
--- lacks. A tunnel whose `AllowedIPs` cover most addresses (`0.0.0.0/0`) carries public hosts, so it cannot be used
--- with `--exit-node`. A `run`, `connect` or `forward` that shares the node reaches only the tailnet, not the tunnel.
--- The PAC file knows the domains and IPv4 addresses. Name a domain in the `DNS` line so a browser sends that
--- domain's names to the proxy.
---
--- `http://127.0.0.1:1080/proxy.pac` is a PAC file for a browser or the system's automatic proxy setting. It sends
--- these to the proxy and the rest direct: full names under the tailnet's suffix (`wiki.example.ts.net`), every short
--- name (`wiki`), the tailnet's addresses, and the tunnel's domains and IPv4 addresses. The proxy refuses any short
--- name the tailnet lacks, including local network names. Write a short name as `wiki/` in Chrome's location bar, or
--- Chrome searches instead.
---
--- Whoever reaches the port acts as the node's user on the tailnet, so the proxy listens on the loopback.
--- `--password-file` requires every client to give that password (any user name), so other programs on the machine
--- cannot use the proxy. Chrome asks for the password once a session over HTTP, and sends none to a SOCKS5 proxy.
--- `--listen` at another address requires `--password-file`. The password crosses that network unencrypted on every
--- connection, and so does any traffic the proxy carries that is not itself encrypted. Use such an address on a
--- network you trust. The proxy serves the PAC file without a password, but only to a request by a number or
--- `localhost`. It does not serve it to another site's page, because the file names the tailnet.
---
--- `http://127.0.0.1:1080/status` shows how the proxy reaches the tailnet. It lists the node, its home DERP region
--- and health, the open tunnels, and the bytes moved. For each peer, it shows the path (`direct ip:port`, or
--- `derp <region>` when relayed), a round trip measured as the page loads, and the bytes received and sent. The page
--- asks for the password when one is set.
---
--- The proxy serves at most 128 clients at once. Another client waits until one ends. It runs until stopped (Ctrl-C,
--- SIGTERM). Exit statuses:
---
--- - 0: stopped.
--- - 2: command line refused.
--- - 5: the node could not join, a tunnel did not come up, a port could not be listened at, or a password file or
---   WireGuard config could not be read, holds no password or config, or is readable by its group or others. For
---   `browse`, 5 also means no browser was found or a managed policy sets its proxy. For `connect`, 5 means the
---   connection failed.
--- - `run` exits with the program's status, 126 if it cannot be run, or 127 if it is not found.
---
--- `cosmic tailscale browse [options]`: the same proxy, and a browser of its own that reaches the tailnet through it.
--- The browser opens at the tailnet's home page, served at the proxy node's own name (`http://cosmic-proxy/`). That
--- page lists a link to each node and Service under its MagicDNS suffix, followed by the status page. Write a node's
--- short name as `hub/` in the location bar. The browser keeps its own profile in the state (`browser/` or
--- `firefox/`), separate from your usual profile. `browse` gives it the PAC file by flag, or in that profile for
--- Firefox. Neither your usual profile nor the system's proxy settings change. A first sign-in prints its URL, as
--- `proxy` does. Open that URL in any browser.
---
--- `browse` always requires a password, from `--password-file` or a random one kept at `<state>/proxy-password` (mode
--- 600). The browser asks for the password once a session, with any user name. On macOS it opens Google Chrome. On
--- Linux it opens the first it finds of Chrome, Chromium, Brave, Edge, Vivaldi and Firefox. Use `--browser` to pick
--- another: `"Brave Browser"`, `firefox`, an app's path, or a program's path. `browse` refuses to open a browser
--- whose managed policy sets a proxy, because `browse` cannot override it. It cannot see a policy from Google's cloud
--- console. A snap browser, such as Ubuntu's Chromium or Firefox, cannot read hidden directories, so it keeps the
--- profile in `~/snap/<name>/common/cosmic-tailnet/`. On Linux, `browse` stops the browser it started when `browse`
--- exits. On macOS, the browser stays open. Quit it before running `browse` with another `--listen`, because a
--- running browser keeps the PAC file it started with.
---
--- If a proxy already serves the address, `browse` opens the browser to that proxy and exits. With `--exit-node`, it
--- exits 5 instead.
---
--- `cosmic tailscale run [options] [--] program [args...]`: runs a program with the tailnet in reach, and exits with
--- its status:
---
---     cosmic tailscale run ssh hub
---     cosmic tailscale run git clone https://code.example.ts.net/will/app
---
--- A program that reads the usual proxy variables (`curl`, `git` over
--- https, `npm`, `pip`, most Go programs) finds a proxy into the tailnet
--- in them. `ssh`, `scp` and `sftp` read none, so each is given a
--- configuration (`-F`) that reads yours and then connects through the
--- proxy, save to a host for which yours has a `ProxyCommand` or
--- `ProxyJump`; a `-F` of your own replaces it. `git` over ssh and
--- `rsync` get the same by `GIT_SSH_COMMAND`, which wins over git's
--- `core.sshCommand`, and `RSYNC_RSH`, unless you set those or `GIT_SSH`.
--- A shell or a script that runs `ssh` itself does not. An `ssh -f` loses
--- its connection as the `run` ends.
---
--- What the tailnet does not name goes out by the machine's own network,
--- directly, whatever proxy the environment named before. The proxy is
--- the run's own, with a password drawn for it, and ends with it. The
--- node is the one a `proxy`, `browse`, `run`, `forward`, `exec` or `machine` already runs,
--- or one it starts, and stops at its end; where the command that ran it
--- ends first, the connections through it end and the next starts it
--- here. The program is not given `TS_AUTHKEY` or `TS_AUTH_KEY`. SIGTERM
--- and SIGHUP are passed to it, and a terminal's Ctrl-C reaches it
--- itself.
---
--- `cosmic tailscale connect host port`: joins standard input and output to a port of the tailnet, for a program that
--- takes a command to connect with. In `~/.ssh/config`, it lets `ssh`, `scp`, `rsync` and `git` over ssh reach the
--- tailnet without `run`:
---
---     Host *.example.ts.net
---       ProxyCommand cosmic tailscale connect %h %p
---
--- `connect` uses the node of a running `proxy`, `browse`, `run` or `forward`. If none is running, it exits 5, so
--- each `ssh` does not start and stop a node. Inside a program started by `run`, `connect` uses that run's proxy
--- unless you name a node.
---
--- `cosmic tailscale forward [options] [port:]host:port...`: listens at a port of 127.0.0.1 and joins each connection
--- to a port of the tailnet, for a program that takes neither a proxy nor a command (a database's app, a game):
---
---     cosmic tailscale forward db:5432 18080:wiki:80
---
--- makes `db`'s 5432 the one here, and `wiki`'s 80 this machine's 18080.
--- It runs until it is stopped, through the node `run` would use. It asks
--- for no password, as such a program could give none: while it runs, any
--- program on this machine reaches those ports as you, so forward the few
--- you need. TLS to a name at 127.0.0.1 fails its certificate check: give
--- the program the name to expect, or use `run`.
---
--- `cosmic tailscale machine [options]`: lets the tailnet run programs on
--- this machine, as `exec` does from another. It joins the tailnet as a
--- node of its own and listens at one port of it. It takes those whom the
--- tailnet's policy grants the capability `cosmic.as/cap/machine` there,
--- and tells any other that reaches the port why not. A grant for it, which opens the port too:
---
---     {"src": ["you@example.com"], "dst": ["tag:build"], "ip": ["tcp:2676"],
---      "app": {"cosmic.as/cap/machine": [{}]}}
---
--- Whoever has it runs any program here, as the user who started `machine`
--- and in the directory it was started in. The policy is asked as a
--- connection begins: one that is open outlives the grant. The programs of
--- a connection end with it. It runs until it is stopped.
---
--- `cosmic tailscale exec [options] host command [args...]`: runs a
--- command of cosmic on the machine `host`, where `machine` runs, and
--- exits with its status:
---
---     cosmic tailscale exec mack sh -c 'cd src && git status && make test'
---     cosmic tailscale exec mack - < script.tl
---
--- The first runs `cosmic sh -c ...` there: a shell, which runs any
--- program of that machine. The command reads the standard input given
--- here, and its two outputs come out as the two here. SIGHUP, SIGINT and
--- SIGTERM are passed to it; SIGQUIT (Ctrl-\) ends `exec` itself, where the
--- machine no longer answers. Where `http_proxy` or `all_proxy` names a proxy
--- on this machine (a `proxy`, a `run`, a sandbox), `exec` goes through that
--- one, unless you name a node or its control server; else through the node `run` would use. It exits
--- 5 where the machine could not be reached, refused, or was lost before the
--- command ended. `connect host 2676` gives a program the machine's own
--- messages ([`cosmic.machine`]), for more than one command at a time.
---
--- Without `--hostname`, each of these commands takes the last name given
--- to a command whose node joined, `cosmic-proxy` before any. Commands of
--- one node find each other by a socket in its state (`proxy.sock`, its
--- user's alone, so it asks for no password).
--- @public

local Flags = require("cosmic.flags")
local Machine = require("cosmic.machine")

local socket: Flags.Option = { value = "path", about = "use this daemon socket instead of the default" }
local json: Flags.Option = { about = "print the reply as JSON" }

local lines: Flags.Option = { about = "print one JSON object per item, one per line" }

--- The slot of the first word that is a program's own, after the options, each of which takes a value, and `named` words;
--- a `--` before it is passed over. Nil for none.
local function own_words(argv: {string}, from: integer, named: integer): integer?
  local slot, left = from, named
  while argv[slot] ~= nil do
    local word = argv[slot]!
    if word == "--" and left == 0 then
      return if argv[slot + 1] ~= nil then slot + 1 else nil end
    end
    if word == "--" and left == named then
      slot = slot + 1
    elseif word:sub(1, 1) == "-" and left == named then
      slot = slot + (if word:find("=", 1, true) ~= nil then 1 else 2 end)
    elseif left == 0 then
      return slot
    else
      slot, left = slot + 1, left - 1
    end
  end
  return nil
end

local port: Flags.Option = { value = "port", about = "the machine's port on the tailnet", default = tostring(Machine.PORT) }

local command: Flags.Command = {
  about = "control Tailscale or run a tailnet proxy",
  usage = "<browse|cert|connect|down|exec|file|forward|logout|machine|ping|proxy|run|serve|status|up|whois> ...",
  examples = {
    { line = "status", about = "show this node and its peers" },
    { line = "whois 100.101.102.103", about = "show the node for an address" },
    { line = "file send report.pdf laptop", about = "send a file with Taildrop" },
    { line = "proxy", about = "serve a proxy into the tailnet at 127.0.0.1:1080, with no Tailscale installed" },
    { line = "proxy --hostname work-laptop", about = "set the node's name on the tailnet" },
    { line = "proxy --exit-node home", about = "reach the internet through the tailnet's node `home` too" },
    { line = "proxy --wireguard home.conf", about = "reach a WireGuard network by the same proxy" },
    { line = "browse", about = "serve the proxy and open a browser of its own into the tailnet" },
    { line = "run git clone https://code.example.ts.net/will/app", about = "run a program with the tailnet in reach" },
    { line = "connect hub 22", about = "pipe to one port, for ssh's ProxyCommand" },
    { line = "forward db:5432", about = "forward a tailnet port to 127.0.0.1 for a program that takes no proxy" },
    { line = "machine --hostname mack", about = "let the tailnet run programs on this machine" },
    { line = "exec mack sh -c 'make test'", about = "run a command on that machine" },
  },
  subcommands = {
    status = {
      about = "show this node and each peer",
      spec = { ["--socket"] = socket, ["--json"] = json },
    },
    whois = {
      about = "show the node an address or name belongs to",
      usage = "[--json] <address|name>",
      spec = { ["--socket"] = socket, ["--json"] = json },
    },
    cert = {
      about = "get the certificate and key for one of the node's names",
      usage = "[options] [domain]",
      spec = {
        ["--socket"] = socket,
        ["--cert-file"] = { value = "file", about = "write the chain here (default <domain>.crt)", dash = "output" },
        ["--key-file"] = { value = "file", about = "write the key here (default <domain>.key)", dash = "output" },
        ["--min-validity"] = { value = "duration", about = "first renew a certificate that expires within this duration, such as 30d" },
      },
    },
    ping = {
      about = "show the round trip to a node and the path it took",
      usage = "[options] <address|name>",
      spec = {
        ["--socket"] = socket, ["--json"] = json,
        ["--kind"] = { value = "kind", about = "set the kind of ping", choices = { "disco", "ICMP", "TSMP", "peerapi" },
          default = "disco" },
      },
    },
    file = {
      about = "send and get files with Taildrop",
      usage = "<get|list|send|targets> ...",
      subcommands = {
        targets = {
          about = "list the nodes that can receive a file",
          spec = { ["--socket"] = socket, ["--json"] = lines },
        },
        send = {
          about = "send a file, or - for standard input, to a target",
          usage = "[--name <name>] <file>|- <target>",
          spec = {
            ["--socket"] = socket,
            ["--name"] = { value = "name", about = "the name the file goes under (default: its own)" },
          },
        },
        list = {
          about = "list the files waiting here",
          spec = { ["--socket"] = socket, ["--json"] = lines },
        },
        get = {
          about = "move the waiting files into a directory",
          usage = "[options] <dir>",
          spec = {
            ["--socket"] = socket,
            ["--wait"] = { about = "wait for a file when none waits" },
            ["--conflict"] = { value = "how", about = "choose what to do when a file name is already taken", choices = { "skip", "overwrite", "rename" },
              default = "skip" },
            ["--keep"] = { about = "leave each file waiting in the daemon too" },
          },
        },
      },
    },
    browse = {
      about = "serve the proxy and open a browser of its own into the tailnet",
      spec = {
        ["--listen"] = { value = "host:port", about = "set the address where the proxy listens", default = "127.0.0.1:1080" },
        ["--hostname"] = { value = "name",
          about = "the node's name on the tailnet (default the last one given, or cosmic-proxy)" },
        ["--state"] = { value = "dir",
          about = "set the directory for the node's keys and browser profile (default: $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--password-file"] = { value = "file",
          about = "a file holding the password (default one made at <state>/proxy-password)" },
        ["--browser"] = { value = "app",
          about = "a Chromium browser or Firefox: a macOS app's name, a program's, or a path" },
        ["--exit-node"] = { value = "name", about = "a node of the tailnet to reach public hosts through (default none)" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
      },
    },
    up = {
      about = "join a tailnet in the desktop",
      usage = "[options]",
      spec = {
        ["--hostname"] = { value = "name", about = "the machine's name on the tailnet (default the last one given, or cosmic)" },
        ["--login-server"] = { value = "url", about = "the control server (default Tailscale's)" },
        ["--control-key"] = { value = "key", about = "set the control server's own key when the page cannot read it" },
        ["--auth-key"] = { value = "key", about = "join with this key, and no sign-in" },
        ["--exit-node"] = { value = "name", about = "a node of the tailnet to reach sites through (empty for none)" },
      },
    },
    down = { about = "leave the tailnet in the desktop and keep the machine's key", usage = "" },
    logout = { about = "leave the tailnet in the desktop and erase the machine's key", usage = "" },
    serve = { about = "print or set whether the tailnet may read the desktop's files", usage = "[on|off]" },
    connect = {
      about = "join standard input and output to a port of the tailnet",
      spec = {
        ["--hostname"] = { value = "name",
          about = "the node's name on the tailnet (default the last one given, or cosmic-proxy)" },
        ["--state"] = { value = "dir",
          about = "set the directory for the node's keys (default: $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
      },
      usage = "[options] host port",
    },
    forward = {
      about = "reach ports of the tailnet at ports of 127.0.0.1",
      spec = {
        ["--hostname"] = { value = "name",
          about = "the node's name on the tailnet (default the last one given, or cosmic-proxy)" },
        ["--state"] = { value = "dir",
          about = "set the directory for the node's keys (default: $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
      },
      usage = "[options] [port:]host:port...",
    },
    run = {
      about = "run a program with the tailnet in reach through its proxy variables",
      spec = {
        ["--hostname"] = { value = "name",
          about = "the node's name on the tailnet (default the last one given, or cosmic-proxy)" },
        ["--state"] = { value = "dir",
          about = "set the directory for the node's keys (default: $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
      },
      usage = "[options] [--] program [args...]",
      rest = function(argv: {string}, from: integer): integer? return own_words(argv, from, 0) end,
    },
    exec = {
      about = "run a command of cosmic on a machine of the tailnet where `machine` runs",
      spec = {
        ["--port"] = port,
        ["--hostname"] = { value = "name",
          about = "the node's name on the tailnet (default the last one given, or cosmic-proxy)" },
        ["--state"] = { value = "dir",
          about = "where the node keeps its keys (default $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
        ["--control-key"] = { value = "key", about = "that server's public key, mkey:…, which a program in a web page cannot ask it for" },
      },
      usage = "[options] host command [args...]",
      rest = function(argv: {string}, from: integer): integer? return own_words(argv, from, 1) end,
    },
    machine = {
      about = "let the tailnet run programs on this machine",
      spec = {
        ["--port"] = port,
        ["--hostname"] = { value = "name",
          about = "the node's name on the tailnet (default the last one given, or cosmic-proxy)" },
        ["--state"] = { value = "dir",
          about = "where the node keeps its keys (default $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--ephemeral"] = { about = "keep no state: the tailnet forgets the node once it stops" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
        ["--control-key"] = { value = "key", about = "that server's public key, mkey:…, which a program in a web page cannot ask it for" },
      },
    },
    proxy = {
      about = "join a tailnet as a node of its own, with no Tailscale installed, and serve an HTTP CONNECT and SOCKS5 proxy into it",
      spec = {
        ["--listen"] = { value = "host:port", about = "set the address where the proxy listens", default = "127.0.0.1:1080" },
        ["--hostname"] = { value = "name",
          about = "the node's name on the tailnet (default the last one given, or cosmic-proxy)" },
        ["--state"] = { value = "dir",
          about = "set the directory for the node's keys (default: $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--ephemeral"] = { about = "keep no state: the tailnet forgets the node once it stops" },
        ["--password-file"] = { value = "file",
          about = "read the password every client gives from this file; needed off the loopback" },
        ["--wireguard"] = { value = "file", about = "the config of a WireGuard tunnel to go through too (default none)" },
        ["--exit-node"] = { value = "name", about = "a node of the tailnet to reach public hosts through (default none)" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
        ["--control-key"] = { value = "key", about = "set the control server's public key, mkey:…, which a program in a web page cannot fetch" },
      },
    },
  },
}

return command
