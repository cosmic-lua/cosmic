--- `cosmic tailnet browse [options]`: the proxy below, and a browser of
--- its own that reaches the tailnet through it. The browser opens at the
--- tailnet's home page, served at the proxy node's own name
--- (`http://cosmic-proxy/`): a link to each node and Service under its
--- MagicDNS suffix, then the
--- status page. Write a node's short name as `hub/` in the location bar.
--- The browser keeps a profile of its own in the state (`browser/`),
--- apart from your usual one, and takes the PAC file by flag: neither
--- your usual profile nor the system's proxy settings change. A first
--- sign-in prints its URL, as `proxy` does: open it in any browser.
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
---
--- `cosmic tailnet proxy [options]`: joins a tailnet as a node of its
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
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "a proxy into a tailnet, in user space",
  usage = "browse|proxy [options]",
  examples = {
    { line = "browse", about = "serve the proxy and open a browser of its own into the tailnet" },
    { line = "proxy", about = "serve a proxy into the tailnet at 127.0.0.1:1080" },
    { line = "proxy --hostname work-laptop", about = "the node's name on the tailnet" },
  },
  subcommands = {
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
      about = "serve an HTTP CONNECT and SOCKS5 proxy into the tailnet",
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
