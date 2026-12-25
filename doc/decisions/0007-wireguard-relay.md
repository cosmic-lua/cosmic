# 0007 a relay that carries WireGuard

status: accepted

## context

A web page cannot send UDP, and some networks drop it. WireGuard speaks
nothing else, so a tunnel from such a place needs a machine that takes its
datagrams over a WebSocket and sends them on as UDP.

A program that does this for anyone is an open relay. A stranger sends
packets anywhere with it, from its owner's address: a flood, a scan, or a way
to a service that only the owner's network reaches.

## decision

`cosmic wireguard relay` follows these rules.

1. **Its owner names each endpoint, and it sends nowhere else.** A client
   asks for one endpoint of that list, by the text its owner gave. Nothing a
   client sends adds to the list or changes an address in it.
2. **It takes back only what that endpoint sends.** Each client has a UDP
   socket of its own, and a datagram from any other source is dropped.
3. **It checks who connects before it gives them anything.** A client gives a
   token of at least 32 characters, read from a file that only its owner may
   read, and compared in constant time. A connection without it gets 401: no
   WebSocket, no UDP socket, and no word on which endpoints there are. The
   token is in no URL and no log line. There is no way to run without one.
4. **A page of another site needs its origin named too.**
5. **It passes WireGuard's messages alone**: the four types, at their sizes.
   A client that sends another is cut off.
6. **What a client can hold is bounded**: the number of clients, the size of a
   datagram, and the bytes that wait. Past a bound a datagram is dropped, as a
   full link drops it.
7. **It holds no WireGuard key.** The tunnel's ends encrypt, so the relay's
   owner sees when and how much, and never what.

A page served over https opens only a `wss://` URL on another machine. With
`--domain` the relay gets a certificate from an ACME authority, and serves the
rules above over TLS alone. At port 80 it answers that authority's check of the
name and sends the rest to https: no token is read there. With no `--domain` it
listens on the loopback, in the clear, for a server in front that holds a
certificate and passes WebSockets on.

## rejected alternatives

- **The client names any endpoint, and the token is enough.** One leaked
  token would then be an open relay.
- **Public addresses alone, without a list.** The endpoint is often on the
  owner's own network, and a flood goes to public addresses.
- **The token in the first message.** A stranger would then hold a WebSocket
  until a timeout, and keep the owner's own clients out.
- **The token in the URL.** Servers in front write URLs to their logs.
- **A check of each handshake against the peer's public key** (its `mac1`).
  The peer makes the same check, and the relay would need a key for each
  endpoint. The list and the token hold without it.

## consequences

- A new endpoint needs a restart of the relay.
- Who holds the token and is cut off cannot be told apart from others who
  hold it: to shut one out, the owner changes the token for all.
- A stranger gets no WebSocket, but can still open connections until the
  server takes no more, and so keep clients, and the authority's check, out.
  Each lasts seconds unless it asks for something. Off the loopback, a firewall
  or the server in front has to stop such a flood.
- An endpoint given as a name goes where its name points as the client
  connects, so the owner trusts that name's DNS.
- The relay writes the token to no log, but a server in front may: it comes in
  a header that such a server does not know for a secret. With `--domain` there
  is no such server.
- A browser tells a page nothing about a refusal, so the relay's own log
  says why.
