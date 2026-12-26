--- What cosmic has at Cloudflare: the store of the desktop (desktop/store) and then the desktop itself, use.cosmic.as. The
--- workflow "desktop" runs it in the project that desktop/store/lay.sh lays out, as `cosmic build` takes none of cosmic's own
--- tree, with the desktop's files beside it.

local Cloudflare = require("cosmic.cloudflare")

local app: Cloudflare.App = {
  name = "cosmic",
  workers = {
    -- First, as the page may ask what only the newer store knows.
    { name = "cosmic-boxes", program = "cmd/boxes", secrets = { "OWNER" } },
    -- With HTML handling, `NAME.html` leads to `NAME`, and a browser takes no answer from the service worker that was led on.
    { name = "cosmic-desktop", files = "../site", html_handling = "none", not_found_handling = "404-page" },
  },
}

return function(argv: {string}): integer return Cloudflare.main(app, argv) end
