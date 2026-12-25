# The desktop at Cloudflare

A trial of [the desktop](../README.md) as static files of Cloudflare, at a `workers.dev` address. No code runs there: `lay.sh DIR` takes
what `publish.sh DIR` laid out and writes, in `out/`, its files with the rules for their addresses and headers.

    sh desktop/cloudflare/lay.sh DIR
    cd desktop/cloudflare && npx wrangler dev      # on this machine, at http://localhost:8787

The workflow "cloudflare trial", started by hand, puts what gh-pages has now there ([`ci/cloudflare.tl`]). `wrangler.json` names
the site for both. HTML handling is off in it: with it, `NAME.html` leads to `NAME`, and a browser takes no answer from the
service worker that was led on.

The tests of the page run against it with `URL=http://localhost:8787/ node desktop/tests/NAME.cjs`.
`builds.db` is larger than a file may be there, so `lay.sh` leaves it out: `cosmic test` in a clone of cosmic is slow at the trial.

[`ci/cloudflare.tl`]: ../../ci/cloudflare.tl
