--- Which modules of a tree the running binary does not carry as the tree has them ([`internal.build.stale_reason`]):
--- a template's. internal/build/reboot_test.tl has the rest.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local reboot = require("internal.build.reboot")
local stale_reason = require("internal.build.stale_reason")
local work = require("internal.build.work")
-- For cosmic.web.csrf_meta, which it requires: the store of these tests holds what they require.
local _ = require("cosmic.web")

Test.policy{ grants = { { path = "cosmic/web/csrf_meta.tmpl", letters = "r" } } }

--- A template counts as the module it compiles to: one the binary carries as the tree has it has not moved, and an
--- edited one, a new one and one that does not compile have, by name, whether or not the tree was built since.
local function test_a_template_that_moved_is_named(tmp: string)
  local function asked(): boolean, string
    local handle = assert(work.open(tmp))
    assert(work.stage(handle, { own = true }))
    local carries, reason = reboot.carries_tree_code(handle), stale_reason.of(handle)
    assert(work.close(handle))
    return carries, reason
  end
  local source = assert(Fs.read("cosmic/web/csrf_meta.tmpl"))
  assert(Fs.mkdirs(tmp .. "/cosmic/web"))
  assert(Fs.write(tmp .. "/cosmic/web/csrf_meta.tmpl", source))
  local carries, reason = asked()
  assert(carries and reason == "", "a template the binary carries moved:" .. reason)
  for _, edited in ipairs({ source .. "<p>edited</p>\n", source .. "{{" }) do
    assert(Fs.write(tmp .. "/cosmic/web/csrf_meta.tmpl", edited))
    carries, reason = asked()
    assert(not carries and reason == " (1 module moved: cosmic.web.csrf_meta)", reason)
  end
  assert(Fs.write(tmp .. "/cosmic/web/csrf_meta.tmpl", source))
  -- Neither is a module: one is an asset, one a test's data.
  for _, dir in ipairs({ "/cmd/cosmic/static", "/internal/testdata" }) do
    assert(Fs.mkdirs(tmp .. dir))
    assert(Fs.write(tmp .. dir .. "/page.tmpl", "{{"))
  end
  carries, reason = asked()
  assert(carries and reason == "", "a template that is no module moved:" .. reason)
  assert(Fs.write(tmp .. "/cosmic/web/nowhere.tmpl", source))
  carries, reason = asked()
  assert(not carries and reason == " (1 module moved: cosmic.web.nowhere)", reason)
end
