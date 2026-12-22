--- `cosmic tailscale <status|whois|cert|ping|file> ...`: asks the
--- machine's own Tailscale node, through tailscaled's LocalAPI, with no
--- `tailscale` binary. A program asks the daemon with
--- [`cosmic.tailscale`].
---
--- `cosmic tailscale <proxy|browse> ...`, below, needs no Tailscale on
--- the machine: it joins a tailnet as a node of its own.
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
--- - `--json` prints the daemon's reply as JSON, for `status`, `whois`,
---   `ping`, `file targets` and `file list`.
--- - `--socket <path>`, after the command, names the daemon's socket, for
---   every command but `proxy` and `browse`, which ask no daemon.
---
--- `cosmic tailscale proxy [options]`: joins a tailnet as a node of its
--- own, in this process, and serves a proxy into it on the loopback. A
--- machine with no Tailscale installed (no root, no TUN device, no
--- route or DNS change) reaches the tailnet's nodes and services through
--- it. A program does the same with [`cosmic.tailnet.proxy`].
---
--- The first run prints a URL to sign the node in. Open it and sign in
--- as the user the tailnet should see. The node keeps its keys in
--- `--state`, so a later run needs no sign-in. `TS_AUTHKEY` signs it in
--- with an auth key instead.
---
--- One port takes three protocols:
---
--- - HTTP CONNECT, for a browser or `curl -x http://127.0.0.1:1080`
---   (`https://` URLs, and anything else over a tunnel).
--- - Plain HTTP to an `http://` URL, one request on each connection.
--- - SOCKS5, for `curl --socks5-hostname 127.0.0.1:1080`,
---   `ssh -o ProxyCommand='nc -X 5 -x 127.0.0.1:1080 %h %p'`, and
---   `ALL_PROXY=socks5h://127.0.0.1:1080`.
---
--- A target is a MagicDNS name (`wiki.example.ts.net`, or `wiki`), a
--- Tailscale Service's name, or an address of the tailnet. The proxy
--- reaches nothing else, so it carries no internet traffic.
---
--- `http://127.0.0.1:1080/proxy.pac` is a PAC file. Give it to a browser
--- or to the system's automatic proxy setting: it sends full names under
--- the tailnet's suffix (`wiki.example.ts.net`), every short name
--- (`wiki`) and the tailnet's addresses to the proxy, and the rest
--- direct. The proxy refuses a short name the tailnet lacks, a local
--- network's among them. Write a short name as `wiki/` in Chrome's
--- location bar, or it searches.
---
--- Whoever reaches the port acts as the node's user on the tailnet, so
--- the proxy listens on the loopback. `--password-file` makes every
--- client give that password (any user name), so other programs on the
--- machine cannot use it: Chrome asks for it once a session, over HTTP
--- (it sends none to a SOCKS5 proxy). `--listen` at another address
--- needs one, which crosses that network unencrypted on every connection,
--- as does what the proxy carries that is not itself encrypted: use such
--- an address on a network you trust. The PAC file is served without a
--- password, to a request by a number or `localhost` and not to another
--- site's page: it names the tailnet.
---
--- `http://127.0.0.1:1080/status` shows how the tailnet is reached: the
--- node, its home DERP region and health, the tunnels open and the bytes
--- moved, and each peer with the path it takes (`direct ip:port`, or
--- `derp <region>`, relayed), a round trip measured as the page loads,
--- and the bytes received and sent. It asks for the password where there
--- is one.
---
--- It serves at most 128 clients at once; one more waits until one ends.
--- It runs until it is stopped (Ctrl-C, SIGTERM). Exit 0 is a stop, 2 a
--- command line it refuses, 5 a node that could not join, a port that
--- could not be listened at, or a password file that could not be read
--- or that its group or others may read; for `browse`, also no browser
--- found, or a managed policy that sets its proxy.
---
--- `cosmic tailscale browse [options]`: the same proxy, and a browser of
--- its own that reaches the tailnet through it. The browser opens at the
--- tailnet's home page, served at the proxy node's own name
--- (`http://cosmic-proxy/`): a link to each node and Service under its
--- MagicDNS suffix, then the status page. Write a node's short name as
--- `hub/` in the location bar. The browser keeps a profile of its own in
--- the state (`browser/`), apart from your usual one, and takes the PAC
--- file by flag: neither your usual profile nor the system's proxy
--- settings change. A first sign-in prints its URL, as `proxy` does: open
--- it in any browser.
---
--- `browse` always asks for a password: `--password-file`, or one it
--- makes at random and keeps at `<state>/proxy-password` (mode 600). The
--- browser asks for it once a session; any user name. It opens Google
--- Chrome (`google-chrome` or `chromium` on Linux); `--browser` names
--- another Chromium browser: `"Brave Browser"`, an app's path, or a
--- program's. On macOS it refuses to start where the browser's managed
--- policy sets a proxy, which its flags cannot override (a policy from
--- Google's cloud console it cannot see). A browser it runs itself, on
--- Linux, is ended when it stops. macOS's stays open: quit it before a
--- `browse` with another `--listen`, as a running browser keeps the PAC
--- file it was started with.
---
--- `browse` where a proxy already serves the address opens the browser
--- to that one, and exits.
--- @public

local Flags = require("cosmic.flags")

local socket: Flags.Option = { value = "path", about = "the daemon's socket, where it is not where it is looked for" }
local json: Flags.Option = { about = "the reply as JSON" }

local command: Flags.Command = {
  about = "this machine's Tailscale; a proxy into a tailnet",
  usage = "<browse|cert|file|ping|proxy|status|whois> ...",
  examples = {
    { line = "status", about = "this node and its peers" },
    { line = "whois 100.101.102.103", about = "who an address is" },
    { line = "file send report.pdf laptop", about = "send a file with Taildrop" },
    { line = "proxy", about = "serve a proxy into the tailnet at 127.0.0.1:1080, with no Tailscale installed" },
    { line = "proxy --hostname work-laptop", about = "the node's name on the tailnet" },
    { line = "browse", about = "serve the proxy and open a browser of its own into the tailnet" },
  },
  subcommands = {
    status = {
      about = "this node and each peer",
      spec = { ["--socket"] = socket, ["--json"] = json },
    },
    whois = {
      about = "the node an address or name belongs to",
      usage = "[--json] <address|name>",
      spec = { ["--socket"] = socket, ["--json"] = json },
    },
    cert = {
      about = "the certificate and key of one of the node's names",
      usage = "[options] [domain]",
      spec = {
        ["--socket"] = socket,
        ["--cert-file"] = { value = "file", about = "write the chain here (default <domain>.crt)", dash = "output" },
        ["--key-file"] = { value = "file", about = "write the key here (default <domain>.key)", dash = "output" },
        ["--min-validity"] = { value = "duration", about = "renew first one that expires within this, such as 30d" },
      },
    },
    ping = {
      about = "the round trip to a node and the path it took",
      usage = "[options] <address|name>",
      spec = {
        ["--socket"] = socket, ["--json"] = json,
        ["--kind"] = { value = "kind", about = "the kind of ping", choices = { "disco", "ICMP", "TSMP", "peerapi" },
          default = "disco" },
      },
    },
    file = {
      about = "Taildrop: send and get files",
      usage = "<get|list|send|targets> ...",
      subcommands = {
        targets = {
          about = "the nodes a file may go to",
          spec = { ["--socket"] = socket, ["--json"] = json },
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
          about = "the files waiting here",
          spec = { ["--socket"] = socket, ["--json"] = json },
        },
        get = {
          about = "move the waiting files into a directory",
          usage = "[options] <dir>",
          spec = {
            ["--socket"] = socket,
            ["--wait"] = { about = "wait for a file when none waits" },
            ["--conflict"] = { value = "how", about = "a name already taken", choices = { "skip", "overwrite", "rename" },
              default = "skip" },
            ["--keep"] = { about = "leave each file waiting in the daemon too" },
          },
        },
      },
    },
    browse = {
      about = "serve the proxy and open a browser of its own into the tailnet",
      spec = {
        ["--listen"] = { value = "host:port", about = "where the proxy listens", default = "127.0.0.1:1080" },
        ["--hostname"] = { value = "name", about = "the node's name on the tailnet", default = "cosmic-proxy" },
        ["--state"] = { value = "dir",
          about = "where the node keeps its keys and the browser its profile (default $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--password-file"] = { value = "file",
          about = "a file holding the password (default one made at <state>/proxy-password)" },
        ["--browser"] = { value = "app",
          about = "a Chromium browser: a macOS app's name or a path (default Google Chrome)" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
      },
    },
    proxy = {
      about = "join a tailnet as a node of its own, with no Tailscale installed, and serve an HTTP CONNECT and SOCKS5 proxy into it",
      spec = {
        ["--listen"] = { value = "host:port", about = "where the proxy listens", default = "127.0.0.1:1080" },
        ["--hostname"] = { value = "name", about = "the node's name on the tailnet", default = "cosmic-proxy" },
        ["--state"] = { value = "dir",
          about = "where the node keeps its keys (default $XDG_DATA_HOME/cosmic/tailnet/<hostname>)" },
        ["--ephemeral"] = { about = "keep no state: the tailnet forgets the node once it stops" },
        ["--password-file"] = { value = "file",
          about = "a file holding the password every client gives; needed off the loopback" },
        ["--control-url"] = { value = "url", about = "the control server (default Tailscale's)" },
      },
    },
  },
}

return command
