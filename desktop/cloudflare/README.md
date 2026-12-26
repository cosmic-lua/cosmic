# The desktop at Cloudflare

[The desktop](../README.md) as static files of Cloudflare. No code runs there: [`../site.tl`] writes, in `out/`,
the files with the rules for their addresses and headers.

    bin/cosmic desktop/site.tl lay desktop/cloudflare/out
    cd desktop/cloudflare && npx wrangler dev      # on this machine, at http://localhost:8787

The workflow "desktop" builds main, runs the browser tests and, where they pass, puts it there ([`../../cmd/deploy/main.tl`]). It runs when a
change to the desktop lands, once a day, and by hand:

    gh api -X POST repos/cosmic-lua/cosmic/actions/workflows/desktop.yml/dispatches -f ref=main

The version that is up then stays beside the new one (`site.tl keep`), for who has it open.

`wrangler.json` is for this machine alone. The site is at https://cosmic-desktop.cosmic-as.workers.dev and at each domain that the
site has in Cloudflare's settings: a deploy does not change those. HTML handling is off in both: with it, `NAME.html` leads to `NAME`,
and a browser takes no answer from the service worker that was led on.

The tests of the page run against it with `URL=http://localhost:8787/ node desktop/tests/NAME.cjs`.

[`../../cmd/deploy/main.tl`]: ../../cmd/deploy/main.tl
[`../site.tl`]: ../site.tl
