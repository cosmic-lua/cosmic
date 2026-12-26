# The store of sealed desktops

[`server.js`] is a Worker of Cloudflare that keeps [desktops](../README.md) which their owners sealed. It holds boxes, each named by a
public key, and lets in only what that key signed. It has no names, no addresses and no passwords, and no key that opens what it holds.

- A `desk` box holds a desktop, and a `door` box holds, sealed by a passkey, the key of one.
- What a box holds has a number. A write says the next one, so a device that is behind is refused and overwrites nothing. What was held
  before stays until the write after.
- To make a box takes an invite. Each is a secret of the Worker, named `INVITE_` and a word, so the repository does not say who may store.
  It has the SHA-256 of a code, how many boxes that may make and the most bytes that a desk may hold,
  `{"hash": "HASH", "desk": 1, "door": 8, "bytes": 100000000}`. `wrangler secret put INVITE_NAME` adds one and `wrangler secret delete` drops
  it at once, with no upload of the server. No one can read it back, and the free plan has room for 64. A code is random and long. A dropped
  invite makes no more boxes, and those that it made stay.
  A desk can take three times those bytes of the account's storage, for what it holds, what it held before and what comes: the free plan has 5 GB
  for all.
- A desk takes 6000 writes a day, each piece and each new number one, and a door 100. An invite makes 100 boxes in all, those that are gone
  among them.
- A new number drops every piece that no number has, those of another device too: one that was refused sends its pieces again.
- A box is deleted by its key, which makes no other. Cloudflare can bring back what an object had in the 30 days before, so what was sealed is gone from there
  only after those.

What it does see: when a box is asked for and from where, its kind and invite, and how large its pieces are and which of them changed.
Anyone can use up the requests that the free plan has for a day, 100,000 for the account: the store then answers no one until midnight UTC.
The desktop goes on without it.

    node desktop/store/test.mjs WRANGLER      # in Cloudflare's own runtime on this machine; WRANGLER is that program

[`server.js`]: server.js
