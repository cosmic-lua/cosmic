# The store of sealed desktops

[`server.js`] is a Worker of Cloudflare that keeps [desktops](../README.md) which their owners sealed. It holds boxes, each named by a
public key, and lets in only what that key signed. It has no names, no addresses and no passwords, and no key that opens what it holds.

- A `desk` box holds a desktop, and a `door` box holds, sealed by a passkey, the key of one.
- What a box holds has a number. A write says the next one, so a device that is behind is refused and overwrites nothing. What was held
  before stays until the write after.
- To make a box takes an invite: `invites.json` has the SHA-256 of each code, with how many boxes it may make and the most bytes that a
  desk may hold, `{"HASH": {"desk": 1, "door": 8, "bytes": 268435456}}`. A code is random and long, as its hash is public here.
- A box is deleted by its key. Cloudflare can bring back what an object had in the 30 days before, so what was sealed is gone from there
  only after those.

What it does see: when a box is asked for, from where, and how large what it holds is.

    node desktop/store/test.mjs WRANGLER      # in Cloudflare's own runtime on this machine; WRANGLER is that program

[`server.js`]: server.js
