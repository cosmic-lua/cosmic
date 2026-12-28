--- `cosmic wireguard proxy [options] <file>`: brings up the WireGuard
--- tunnel of a config file, as `wg-quick` takes one, in this process, and
--- serves a proxy into it on the loopback. `cosmic wireguard relay`, below,
--- carries WireGuard for clients that have no UDP.
---
---     cosmic wireguard proxy home.conf
---     curl -x http://127.0.0.1:1080 http://nas/
---
--- It needs no root and no WireGuard on the machine, and changes none of
--- its interfaces, routes or DNS: a program reaches the tunnel only
--- through the proxy. A program does the same with [`cosmic.wireguard`].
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
--- A target is an address that a peer's `AllowedIPs` holds, or a name,
--- which the config's `DNS` servers are asked for through the tunnel.
--- Nothing goes out by the machine's own network: a target that no peer
--- takes is refused, and so is a name where the config has no `DNS`
--- line.
---
--- The config's keys that say what the tunnel is are read: `PrivateKey`,
--- `Address`, `ListenPort`, `DNS` and `MTU`, and a peer's `PublicKey`,
--- `PresharedKey`, `Endpoint`, `AllowedIPs` and `PersistentKeepalive`. A
--- file with another key is refused, and the complaint names the line:
--- `PreUp`, `PostUp`, `PreDown` and `PostDown` run commands, `Table` and
--- `FwMark` steer the kernel's routes, and `SaveConfig` writes the file.
--- No complaint shows a key.
---
--- The file holds a private key, so it is refused where its group or
--- others may read it. Two tunnels with one private key take each other's
--- traffic: do not run this beside a `wg-quick` with the same file.
---
--- Whoever reaches the port acts as you in the tunnel, so the proxy
--- listens on the loopback. `--password-file` makes every client give
--- that password (any user name), so other programs on the machine cannot
--- use it. `--listen` at another address needs one, which crosses that
--- network unencrypted on every connection, as does what the proxy
--- carries that is not itself encrypted.
---
--- WireGuard tells nobody that it refused a packet: the peer is not asked
--- before the first connection, and one that fails says where no
--- handshake was answered.
---
--- It serves at most 128 clients at once; one more waits until one ends.
--- It runs until it is stopped (Ctrl-C, SIGTERM). Exit 0 is a stop, 2 a
--- command line it refuses, 5 a config it refuses, a file that could not
--- be read or that its group or others may read, an `Endpoint` whose name
--- has no address, or a port that is taken.
---
--- `cosmic wireguard relay [options] <endpoint>...` carries WireGuard's
--- datagrams for clients that have no UDP, such as a web page: they come
--- over a WebSocket, and go on as UDP.
---
---     (umask 077; cosmic -e 'print(Codec.base64url(Rand.entropy(32)!))' > relay.token)
---     cosmic wireguard relay --token-file relay.token --origin https://app.example.com 192.0.2.1:51820
---
--- It sends only to the endpoints on its command line, and only what has
--- the form of a WireGuard message. An endpoint is a numeric address or a
--- name with a port; a name is looked up as each client connects.
---
--- Each client gives the token in the file, at least 32 characters, and a
--- web page's site must be named with `--origin`, which may come more than
--- once. A client without the token is refused before it gets anything.
--- The relay needs no key of the tunnel, and cannot read what it carries.
---
--- A page served over `https://` opens only `wss://` URLs off its own
--- machine, which takes a certificate. On a machine with a public name,
--- the relay gets its own from Let's Encrypt, and renews it:
---
---     cosmic wireguard relay --domain relay.example.com --agree-tos --token-file relay.token \
---       --origin https://app.example.com 192.0.2.1:51820
---
--- Clients then connect to `wss://relay.example.com/`. It listens at port
--- 443 of every IPv4 address (`--listen '[::]:443'` takes IPv6 too), and
--- at port 80 of the same, where Let's Encrypt checks the name: both have
--- to be reached from outside. Port 80 sends anything else to port 443,
--- whatever `--listen` says. On Linux a user other than root needs
--- `CAP_NET_BIND_SERVICE` for them. The certificate and its keys stay in
--- `--state`, and one relay at a time uses that directory. `--directory`
--- names another ACME server, and needs a `--state` of its own. While
--- the authority cannot be reached or cannot check the name, the relay
--- says so and tries again. With no certificate yet, it ends where the
--- authority refuses for good; a renewal is always tried again. Clients
--- need a post-quantum key exchange, as today's browsers have.
---
--- With no `--domain` it listens on the loopback, in the clear, for
--- clients on the machine or a server in front that has a certificate and
--- passes WebSockets on. Off the loopback (`--listen`) the token crosses
--- the network unencrypted. The token comes in the
--- `Sec-WebSocket-Protocol` header, as a browser sends no other, and a
--- server in front may log it: Caddy does with each request that it could
--- not pass on, unless its log's `format filter` deletes both
--- `request>headers>Sec-Websocket-Protocol` and
--- `request>headers>Sec-WebSocket-Protocol`.
---
--- It serves at most 64 clients at once, and one more gets 503. Its lines
--- on standard error say who came, who went and why one was refused, and
--- never show the token. Its exit codes are `proxy`'s, and 5 is also a
--- certificate that the authority refused.
---
--- `cosmic wireguard <up|down|status>` runs only in a terminal of the desktop ([`cmd.cosmic.help.desktop`]), whose sites then go
--- through the tunnel. A browser sends no UDP, so it needs a relay:
---
--- - `up <file> --relay wss://relay.example.com/` brings the tunnel of a config up, and asks for the relay's token. The config and
---   the token are kept with the desktop's keys, where no program reads them, so a later `up` needs no words. The file still holds
---   the private key: remove it. Where AllowedIPs takes every address, every site goes through the tunnel, and none goes another way while it is not up;
---   what goes to the companies of agents' models, what an agent's programs fetch, and `git` with a GitHub token still use the browser's own connection.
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
