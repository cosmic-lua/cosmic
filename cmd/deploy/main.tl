--- What cosmic has at Cloudflare: the store of use.cosmic.as (desktop/store). desktop/store/lay.sh lays this out beside the
--- program, as `cosmic build` takes none of cosmic's own tree, and ci/desktop-deploy.sh runs it there.

local Cloudflare = require("cosmic.cloudflare")

local app: Cloudflare.App = {
  name = "cosmic",
  workers = {
    { name = "cosmic-boxes", program = "cmd/boxes", secrets = { "OWNER" } },
  },
}

return function(argv: {string}): integer return Cloudflare.main(app, argv) end
