--- Deploys cosmic's Cloudflare workers in order: the desktop store (desktop/store), GitHub sign-in (desktop/sign_in),
--- and the desktop itself (use.cosmic.as). The "desktop" workflow runs this in the project that desktop/store/lay.sh
--- lays out, with the desktop's files beside it, because `cosmic build` takes none of cosmic's own tree.

local Cloudflare = require("cosmic.cloudflare")
local Fs = require("cosmic.fs")

local app: Cloudflare.App = {
  name = "cosmic",
  workers = {
    -- First, because the page may ask for what only the newer store knows.
    { name = "cosmic-boxes", program = "cmd/boxes", secrets = { "OWNER" } },
    { name = "cosmic-sign-in", program = "cmd/sign_in", copies = "near" },
    -- With HTML handling, `NAME.html` redirects to `NAME`, and a browser rejects a redirected response from the
    -- service worker.
    { name = "cosmic-desktop", files = "../site", html_handling = "none", not_found_handling = "404-page" },
  },
}

return function(argv: {string}): integer
  -- Any other folder there would take the desktop's place.
  local page = Fs.read("../site/index.html")
  if page == nil then
    local _, _ = Fs.stderr:write("deploy: ../site is not the desktop: desktop/store/README.md says how to lay it out\n")
    return 5
  end
  return Cloudflare.main(app, argv)
end
