--- What cosmic has at Cloudflare: the store of the desktop (desktop/store), its sign-in to GitHub (desktop/sign_in) and then the desktop itself, use.cosmic.as. The
--- workflow "desktop" runs it in the project that desktop/store/lay.sh lays out, as `cosmic build` takes none of cosmic's own
--- tree, with the desktop's files beside it.

local Cloudflare = require("cosmic.cloudflare")
local Fs = require("cosmic.fs")

local app: Cloudflare.App = {
  name = "cosmic",
  workers = {
    -- First, as the page may ask what only the newer store knows.
    { name = "cosmic-boxes", program = "cmd/boxes", secrets = { "OWNER" } },
    { name = "cosmic-sign-in", program = "cmd/sign_in", copies = "near" },
    -- With HTML handling, `NAME.html` leads to `NAME`, and a browser takes no answer from the service worker that was led on.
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
