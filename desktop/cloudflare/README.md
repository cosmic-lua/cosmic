# The desktop at Cloudflare

[The desktop](../README.md) as static files of Cloudflare. No code runs there: `lay.sh DIR` takes what `publish.sh DIR` laid out and
writes, in `out/`, its files with the rules for their addresses and headers.

    sh desktop/cloudflare/lay.sh DIR
    cd desktop/cloudflare && npx wrangler dev      # on this machine, at http://localhost:8787

The workflow "cloudflare", started by hand on main, puts what gh-pages has now there ([`ci/cloudflare.tl`]):

    gh api -X POST repos/cosmic-lua/cosmic/actions/workflows/cloudflare.yml/dispatches -f ref=main

`wrangler.json` names the site for both, which is at https://cosmic-desktop.cosmic-as.workers.dev and at each domain that the
site has in Cloudflare's settings: a deploy does not change those. HTML handling is off in it: with it, `NAME.html` leads to `NAME`,
and a browser takes no answer from the service worker that was led on.

The tests of the page run against it with `URL=http://localhost:8787/ node desktop/tests/NAME.cjs`.

[`ci/cloudflare.tl`]: ../../ci/cloudflare.tl
