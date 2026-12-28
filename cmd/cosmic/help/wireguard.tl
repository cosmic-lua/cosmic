--- `cosmic wireguard proxy [options] <file>`: brings up the WireGuard
--- tunnel of a config file, as `wg-quick` takes one, in this process, and
--- serves a proxy into it on the loopback. `cosmic wireguard relay`, below,
--- carries WireGuard for clients that have no UDP.
---
---     cosmic wireguard proxy home.conf
---     curl -x http://127.0.0.1:1080 http://nas/
---
--- It needs no root and no WireGuard on the machine, and changes none of its interfaces, routes or DNS: a program
--- reaches the tunnel only through the proxy. A program does the same with [`cosmic.wireguard`].
---
--- One port takes three protocols:
---
--- - HTTP CONNECT, for a browser or `curl -x http://127.0.0.1:1080` (`https://` URLs, and anything else over a
---   tunnel).
--- - Plain HTTP to an `http://` URL, one request on each connection.
--- - SOCKS5, for `curl --socks5-hostname 127.0.0.1:1080`, `ssh -o ProxyCommand='nc -X 5 -x 127.0.0.1:1080 %h %p'`,
---   and `ALL_PROXY=socks5h://127.0.0.1:1080`.
---
--- A target is an address that a peer's `AllowedIPs` holds, or a name, which the config's `DNS` servers are asked for
--- through the tunnel. Nothing goes out by the machine's own network: a target that no peer takes is refused, and so
--- is a name where the config has no `DNS` line.
---
--- The proxy reads only the config keys that define the tunnel: `PrivateKey`, `Address`, `ListenPort`, `DNS` and
--- `MTU`, and a peer's `PublicKey`, `PresharedKey`, `Endpoint`, `AllowedIPs` and `PersistentKeepalive`. A file with
--- any other key is refused, and the error names the line. `PreUp`, `PostUp`, `PreDown` and `PostDown` run commands,
--- `Table` and `FwMark` steer the kernel's routes, and `SaveConfig` writes the file. No error shows a key.
---
--- The file holds a private key, so it is refused where its group or others may read it. Two tunnels with one private
--- key take each other's traffic: do not run this beside a `wg-quick` with the same file.
---
--- Whoever reaches the port acts as you in the tunnel, so the proxy listens on the loopback. `--password-file`
--- requires every client to give that password (with any user name), so other programs on the machine cannot use the
--- proxy. `--listen` on another address requires `--password-file`. The password crosses that network unencrypted on
--- every connection, as does any unencrypted traffic the proxy carries.
---
--- WireGuard does not report refused packets. The proxy does not contact the peer before the first connection, and a
--- failed connection reports when no handshake was answered.
---
--- The proxy serves at most 128 clients at once. Another client waits until one ends. It runs until stopped (Ctrl-C,
--- SIGTERM). Exit 0 means a stop, and exit 2 means a refused command line. Exit 5 means a refused config, an
--- unreadable file, a file readable by its group or others, an `Endpoint` whose name has no address, or a port
--- already in use.
---
--- `cosmic wireguard relay [options] <endpoint>...` carries WireGuard datagrams for clients without UDP, such as a
--- web page. Datagrams arrive over a WebSocket and leave as UDP.
---
---     (umask 077; cosmic -e 'print(Codec.base64url(Rand.entropy(32)!))' > relay.token)
---     cosmic wireguard relay --token-file relay.token --origin https://app.example.com 192.0.2.1:51820
---
--- The relay sends only to the endpoints on its command line, and only data shaped like a WireGuard message. An
--- endpoint is a numeric address or a name with a port. The relay looks up a name each time a client connects.
---
--- Each client gives the token from the file (at least 32 characters). Name a web page's site with `--origin`, which
--- you may pass more than once. A client without the token is refused before it receives anything. The relay needs no
--- tunnel key and cannot read what it carries.
---
--- A page served over `https://` opens only `wss://` URLs off its own machine, which requires a certificate. On a
--- machine with a public name, the relay gets a certificate from Let's Encrypt and renews it:
---
---     cosmic wireguard relay --domain relay.example.com --agree-tos --token-file relay.token \
---       --origin https://app.example.com 192.0.2.1:51820
---
--- Clients then connect to `wss://relay.example.com/`. The relay listens on port 443 of every IPv4 address
--- (`--listen '[::]:443'` takes IPv6 too) and on port 80 of the same addresses for Let's Encrypt checks. Both ports
--- must be reachable from outside. Port 80 redirects any other request to port 443, whatever `--listen` says. On
--- Linux, a user other than root needs `CAP_NET_BIND_SERVICE` for those ports. The certificate and its keys stay in
--- `--state`, and only one relay at a time uses that directory. `--directory` names another ACME server and needs a
--- `--state` of its own. While the authority cannot be reached or cannot check the name, the relay says so and tries
--- again. With no certificate yet, the relay exits if the authority refuses permanently. It always retries a renewal.
--- Clients need a post-quantum key exchange, as today's browsers have.
---
--- Without `--domain`, the relay listens in the clear on the loopback for clients on the machine or a server in front
--- that has a certificate and passes WebSockets on. Off the loopback (`--listen`), the token crosses the network
--- unencrypted. The token arrives in the `Sec-WebSocket-Protocol` header because browsers send no other, so a server
--- in front may log it. Caddy logs it on each request it cannot pass on, unless its log's `format filter` deletes
--- both `request>headers>Sec-Websocket-Protocol` and `request>headers>Sec-WebSocket-Protocol`.
---
--- The relay serves at most 64 clients at once. Additional clients get 503. Its lines on standard error report who
--- connected, who disconnected, and why a client was refused. They never show the token. It uses the same exit codes
--- as `proxy`, and also exits 5 if the authority refuses a certificate.
---
--- `cosmic wireguard <up|down|status>` runs only in a terminal of the desktop ([`cmd.cosmic.help.desktop`]), whose
--- sites then go through the tunnel. A browser sends no UDP, so it needs a relay:
---
--- - `up <file> --relay wss://relay.example.com/` starts the tunnel from `<file>` and asks for the relay's token. The
---   config and token are stored with the desktop's keys, where no program can read them, so a later `up` needs no
---   arguments. The file still holds the private key, so remove it. When AllowedIPs covers every address, every site
---   goes through the tunnel, and no site uses another path while the tunnel is down. Traffic to the companies of
---   agents' models, what an agent's programs fetch, and `git` with a GitHub token still use the browser's own
---   connection.
--- - `down` ends the tunnel, and with `--forget` erases the config and the token.
--- - `status` prints the tunnel and its peers. It exits 1 when the tunnel is not up.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "proxy into a WireGuard tunnel, or relay",
  usage = "<down|proxy|relay|status|up> ...",
  examples = {
    { line = "proxy home.conf", about = "serve a proxy into the tunnel at 127.0.0.1:1080, with no WireGuard installed" },
    { line = "relay --token-file relay.token 192.0.2.1:51820", about = "carry WireGuard over a WebSocket at 127.0.0.1:1081 to that endpoint" },
    { line = "relay --domain relay.example.com --agree-tos --token-file relay.token --origin https://app.example.com 192.0.2.1:51820", about = "serve wss://relay.example.com/ to that site's pages, with a certificate from Let's Encrypt" },
  },
  subcommands = {
    up = {
      about = "in the desktop: bring a tunnel up",
      usage = "[--relay url] [file]",
      spec = {
        ["--relay"] = { value = "url", about = "the relay's address, wss://...; it is needed with a new config" },
      },
    },
    down = {
      about = "in the desktop: end the tunnel",
      usage = "[--forget]",
      spec = { ["--forget"] = { about = "erase the config and the token too" } },
    },
    status = { about = "in the desktop: show the tunnel and its peers", usage = "" },
    proxy = {
      about = "bring up a tunnel in this process, with no root, and serve an HTTP CONNECT and SOCKS5 proxy into it",
      usage = "[options] <file>",
      spec = {
        ["--listen"] = { value = "host:port", about = "where the proxy listens", default = "127.0.0.1:1080" },
        ["--password-file"] = { value = "file",
          about = "a file holding the password every client gives; needed off the loopback" },
      },
    },
    relay = {
      about = "carry WireGuard between WebSocket clients that give a token and the UDP endpoints named",
      usage = "[options] <endpoint>...",
      spec = {
        ["--listen"] = { value = "host:port",
          about = "where the relay listens (default 127.0.0.1:1081, or 0.0.0.0:443 with --domain)" },
        ["--domain"] = { value = "name", about = "this machine's public name, to serve wss:// with a certificate for it" },
        ["--agree-tos"] = { about = "accept the certificate authority's terms of service; needed with --domain" },
        ["--directory"] = { value = "url", about = "use another ACME server directory instead of Let's Encrypt; needs --state" },
        ["--state"] = { value = "dir",
          about = "where the certificate is kept (default $XDG_DATA_HOME/cosmic/wireguard-relay/<name>)" },
        ["--token-file"] = { value = "file", about = "a file holding the token every client gives; needed" },
        ["--origin"] = { value = "url", about = "a site whose pages may connect; may be repeated" },
      },
    },
  },
}

return command
