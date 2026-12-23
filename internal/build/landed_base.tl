--- What a check asks of the files main's checks already passed ([`internal.build.landed`]): an interface of its own, so that
--- the code of a check that asks does not hold what reads git, whose every change would then be a change to the check.
local record landed_base
  interface Base
    --- Which of `paths`, from the root, hold the bytes they held at the base: true for each that does.
    same: function(Base, paths: {string}): {string: boolean}
    --- Whether every one of `paths` holds the bytes it held at the base.
    all: function(Base, paths: {string}): boolean
    --- Whether a check made by `modules` runs as it did at the base.
    runs: function(Base, modules: {string}): boolean
    --- Whether the tree still holds every file of the base whose path matches one of `patterns`, whatever it holds now.
    keeps: function(Base, patterns: {string}): boolean
  end
end

return landed_base
