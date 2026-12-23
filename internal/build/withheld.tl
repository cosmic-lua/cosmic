--- The globals and fields of `package` cosmic's runtime removes, which the checker withholds from a program so that it
--- refuses a use of one as the runtime would fail it ([`internal.build.tree_program`]'s `globals`).
---
--- They are spelled here, not read from [`cosmic.removed`], so that what a compile accepts is decided by this module alone,
--- which the compile identity holds ([`internal.build.code_identity`]), and an edit to the rest of the catalog -- the replacements a
--- refusal quotes -- compiles nothing again. internal/build/withheld_test.tl holds them to the catalog's.

local type Scopes = require("lang.scopes")

local record withheld
  --- The globals cosmic's runtime removes: [`cosmic.removed`]'s `order`.
  mut globals: {string}
  --- The fields of `package` the runtime removes ([`core/surface.c`]'s `clear_field` calls): [`cosmic.removed`]'s
  --- `package_fields`.
  mut package_fields: {string}
  --- The adjustment a build makes to the globals the standard library's declarations declare ([`Driver.Options`]'s
  --- `adjust`): the withheld names taken away, and `_G`, which the checker resolves itself, added. The tree's build
  --- ([`internal.build.tree_program`]) and the seed's ([`internal.build.seed`]) make it alike, so the seed refuses a use of a withheld
  --- name as the build does.
  adjust: function(globals: mut {string: Scopes.Global})
end

withheld.globals = { "io", "os", "debug", "dofile", "loadfile" }
withheld.package_fields = { "path", "cpath", "loadlib", "searchpath" }

function withheld.adjust(globals: mut {string: Scopes.Global})
  for _, name in ipairs(withheld.globals) do
    globals[name] = nil
  end
  globals["_G"] = { space = "value", const = false }
end

return withheld
