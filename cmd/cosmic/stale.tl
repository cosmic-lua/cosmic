--- Whether the tool is older than the tree it is run in, for the verbs [`cmd.cosmic.dispatch`] runs: each check
--- loads internal.build.reboot, and the modules it requires, only where the tool may be held to a tree, so a release's verbs
--- load none of it. `--version`, `-e` and `-`, which hold the tool to no tree, load it only to say that a checkout's
--- own tool is older than the checkout ([`stale.say_if_stale`]).

local logger = require("internal.build.logger")
local log = logger.log

local record stale
end

--- [`reboot.stale_exit`] for a verb run in the working directory. It loads
--- internal.build.reboot, and the modules it requires, only where the tool may be
--- held to a tree: where the working directory cannot be resolved, is
--- cosmic's own tree, or is refused by [`tree.standing`], and where the
--- tool is the own tool of a checkout that is still cosmic's own tree
--- ([`tree.checkout`]). A release, or a copy of a tool run from outside its
--- checkout's build directory, is held to none in a project. So `help`'s
--- index, and the `fresh` verbs whose own modules do not require
--- internal.build.reboot, start without it there.
function stale.exit(argv: {string}, reads: boolean): integer?
  local Fs = require("cosmic.fs")
  local here, _ = Fs.absolute(".")
  if here ~= nil then
    local tree = require("internal.build.tree")
    local standing, _ = tree.standing(here)
    if standing ~= nil and not standing.own and
        tree.checkout(require("cosmic.store").meta("built_from")) == nil then
      return nil
    end
  end
  return require("internal.build.reboot").stale_exit(argv, reads)
end

--- [`reboot.checkout_exit`] for a verb run in the project at `root`. It
--- loads internal.build.reboot only where the tool is the own tool of a checkout
--- that is still cosmic's own tree ([`tree.checkout`]): any other tool,
--- a release among them, holds itself to no checkout, and that check
--- returns nil for it.
function stale.checkout_exit(argv: {string}, root: string): integer?
  if require("internal.build.tree").checkout(require("cosmic.store").meta("built_from")) == nil then
    return nil
  end
  return require("internal.build.reboot").checkout_exit(argv, root)
end

--- Says on standard error where a run that holds the tool to no tree (`--version`, `-e`, `-`) uses a tool older than the
--- checkout it was built from ([`reboot.stale_note`]). It reads and rebuilds nothing; a release, which records no
--- checkout, loads nothing here.
function stale.say_if_stale()
  local built = require("cosmic.store").meta("built_from")
  if built == nil or require("internal.build.tree").checkout(built) == nil then return end
  local note = require("internal.build.reboot").stale_note()
  if note ~= nil then log:complain(note) end
end

return stale
