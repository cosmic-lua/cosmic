--- Interface for querying files that main's checks already passed ([`internal.build.landed`]). It is separate so that
--- a check using it does not depend on the git-reading code, whose every change would count as a change to the check.
local record landed_base
  interface Base
    --- Returns which of `paths` (relative to the root) hold the same bytes as in the base, mapping each matching path
    --- to true.
    same: function(Base, paths: {string}): {string: boolean}
    --- Returns true if every path in `paths` holds the same bytes as in the base.
    all: function(Base, paths: {string}): boolean
    --- Returns true if a check made by `modules` runs the same as at the base.
    runs: function(Base, modules: {string}): boolean
    --- Returns true if the tree still has every file from the base whose path matches any of `patterns`, regardless
    --- of its current contents.
    keeps: function(Base, patterns: {string}): boolean
  end
end

return landed_base
