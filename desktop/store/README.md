# The store of sealed desktops

[`boxes.tl`] is a web server that keeps [desktops](../README.md) which their owners sealed. [`../../cmd/deploy/main.tl`] puts it at Cloudflare as the Worker `cosmic-boxes`, beside `cosmic-sign-in` ([`../sign_in/relay.tl`]) and the page, and it runs anywhere else as well. It holds boxes, each named by a
public key, and lets in only what that key signed. It has no mail addresses and no passwords, no names but those that its owner gave the invites, and no key that opens what it holds.

- A `desk` box holds a desktop, and a `door` box holds, sealed by a passkey, the key of one.
- What a box holds has a number. A write says the next one, so a device that is behind is refused and overwrites nothing. What was held
  before stays until the write after.
- To make a box takes an invite: a random code, whose SHA-256 the server keeps. One lets one person have one desk, of 50 MB, and a few doors.
  It makes a desk for 7 days, and doors for as long as that desk is there.
  A desk can take three times those bytes of the account's storage, for what it holds, what it held before and what comes: the free plan has 5 GB
  for all.
- The first invite is the owner's. The variable `OWNER` of the program is the SHA-256 of its code, which the Worker has as a secret. With another one,
  the old owner's desk stays, and invites nobody. The desk that it made invites others, with `cosmic desktop store invite NAME`, sees how large each
  one's desk is and when it was saved, and ends an invite with the boxes that it made. The names are the owner's own, and the server can read
  them.
- Each desk may send the owner feedback, `cosmic desktop feedback`, the owner's own too: 10 a day, and 200 wait at most. It stays until the owner deletes it, with the name of the invite. It is sealed to an ML-KEM-768 key of the owner's
  desk, so what the server keeps tells it who sent it, when and how much. Which key that is, the server says: whoever runs it could give
  another one and read what comes after.
- With the owner's desk goes its key: what waited for the owner is deleted, as nothing opens it, and nobody can send more until there is another
  desk of the owner's.
- Who has no invite asks for one, `cosmic desktop store ask`, with words that are sealed in the same way. The code is made on their device: the server
  gets its hash, and never learns the code before it is used, and the owner says yes to that, `cosmic desktop feedback NUMBER --invite NAME`. The invite then makes a desk for 30 days.
  A network asks 3 times a day, 50 wait at most, each for 30 days, and the server keeps the network's address
  for one day, to count that. No timer runs there: what has a time of its own goes with the first write after it. Who has very many networks can fill those 50 places: the owner then says no to them, one by one.
- A desk takes 6000 writes a day, each piece and each new number one, and a door 100. An invite makes 100 boxes in all, those that are gone
  among them.
- A new number drops every piece that no number has, those of another device too: one that was refused sends its pieces again.
- A box is deleted by its key, which makes no other. Cloudflare can bring back what an object had in the 30 days before, so what was sealed, and a network's address, is gone from there
  only after those.

What it does see: when a box is asked for and from where, its kind and invite, the names that the owner gave the invites, and how large its pieces are and which of them changed.
Anyone can use up the requests that the free plan has for a day, 100,000 for the account: the store then answers no one until midnight UTC. The same holds for
the 100,000 rows that all programs of the account may write in a day: a piece of 1 MB is about 20, and a small one or a new number 2 to 5.
The desktop goes on without it.

The workflow "desktop" puts it at Cloudflare with the page, just before it, where its tests pass, and fails after that where the store does not
refuse who does not sign. The first time, and to give it another `OWNER`, a person puts all of them there, the page as main's last run of the
workflow laid it out (kept for a day; the workflow can be started by hand), with an API token of Cloudflare's as [web-deploy.md] says:

    mkdir /tmp/both && sh desktop/store/lay.sh /tmp/both/project
    gh run download RUN -n cloudflare-site -D /tmp/both/site
    cd /tmp/both/project && OWNER=... cosmic cmd/deploy/main.tl --secret OWNER

On a machine of one's own, `cosmic build cmd/boxes` there makes a program that listens at PORT of the loopback and keeps its files where it is
started. [`boxes_test.tl`] tests it, and [`../tests/store.cjs`] with two browsers, in
Cloudflare's own runtime where WRANGLER names that program.

[`../../cmd/deploy/main.tl`]: ../../cmd/deploy/main.tl
[`../sign_in/relay.tl`]: ../sign_in/relay.tl
[`../tests/store.cjs`]: ../tests/store.cjs
[`boxes.tl`]: boxes.tl
[`boxes_test.tl`]: boxes_test.tl
[web-deploy.md]: ../../doc/guides/web-deploy.md
