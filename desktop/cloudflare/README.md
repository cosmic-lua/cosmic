# The desktop at Cloudflare

A trial of [the desktop](../README.md) as static files of Cloudflare, at a `workers.dev` address. No code runs there: `lay.sh DIR` takes
what `publish.sh DIR` laid out and writes, in `out/`, its files with the rules for their addresses and headers.

    sh desktop/cloudflare/lay.sh DIR
    cd desktop/cloudflare && npx wrangler dev      # on this machine, at http://localhost:8787
    cd desktop/cloudflare && npx wrangler deploy   # with CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID

The tests of the page run against it with `URL=http://localhost:8787/ node desktop/tests/NAME.cjs`.
`builds.db` is larger than a file may be there, so `lay.sh` leaves it out: `cosmic test` in a clone of cosmic is slow at the trial.
