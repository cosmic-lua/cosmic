--- Whether the tool is older than the tree it is run in, for the verbs [`cmd.cosmic.dispatch`] runs: each check
--- loads internal.build.reboot, and the modules it requires, only where the tool may be held to a tree, so a release's verbs
--- load none of it, and a checkout's own tool that its checkout records as it stands loads none of it either
--- ([`internal.build.fresh_tool`]). `--version`, `-e` and `-`, which hold the tool to no tree, never load it: they only
--- say that a checkout's own tool is older than the checkout ([`stale.say_if_stale`]).

local logger = require("internal.build.logger")
local log = logger.log

local record stale
end

--- Whether this is a `cosmic lsp` handed the session of the process it replaced ([`handoff.given`]), or one that took the
--- place of a listener ([`handoff.listener`]). Nothing is to refuse
--- it as it starts, a lean tool's own build ([`reboot.lean_exit`]) included, since that would end the editor's session, or leave its editors
--- nothing to connect to: it holds itself to its checkout before the first message it was handed ([`internal.build.lsp`]'s
--- `reentry`), or before it listens, and where that fails it says so and serves on.
function stale.goes_on(argv: {string}): boolean
  if argv[1] ~= "lsp" then return false end
  local Env = require("cosmic.env")
  if Env.read("COSMIC_LSP_HANDOFF") == nil and Env.read("COSMIC_LSP_LISTENER") == nil then
    return false
  end
  local handoff = require("internal.build.lsp.handoff")
  return handoff.given() ~= nil or handoff.listener() ~= nil
end

--- In a page, hands `argv` to the tool of cosmic's own tree where `root` is one ([`page_tool.enter`]).
local function in_page(argv: {string}, root: string): integer?
  local names, _ = require("cosmic.sys").uname()
  if names == nil or names.sysname ~= "wasi" then return nil end
  return require("internal.build.page_tool").enter(root, argv)
end

--- [`reboot.stale_exit`] for a verb run in the working directory. It loads
--- internal.build.reboot, and the modules it requires, only where the tool may be
--- held to a tree: where the working directory cannot be resolved, is
--- cosmic's own tree, or is refused by [`tree.standing`], and where the
--- tool is the own tool of a checkout that is still cosmic's own tree
--- ([`tree.checkout`]). A release, or a copy of a tool run from outside its
--- checkout's build directory, is held to none in a project. So `help`'s
--- index, and the `fresh` verbs whose own modules do not require
--- internal.build.reboot, start without it there. A tool that goes on with an
--- editor's session, or for a listener, is not checked here ([`stale.goes_on`]).
function stale.exit(argv: {string}, reads: boolean): integer?
  if stale.goes_on(argv) then return nil end
  local Fs = require("cosmic.fs")
  local here, _ = Fs.absolute(".")
  if here ~= nil then
    local entered = in_page(argv, here)
    if entered ~= nil then return entered end
    local tree = require("internal.build.tree")
    local standing, _ = tree.standing(here)
    if standing ~= nil and not standing.own and
        tree.checkout(require("cosmic.store").meta("built_from")) == nil then
      return nil
    end
  end
  return require("internal.build.reboot").stale_exit(argv, reads)
end

--- [`reboot.checkout_exit`] for a verb or a run of a file in the project at `root`. It
--- loads internal.build.reboot only where the tool is the own tool of a checkout
--- that is still cosmic's own tree ([`tree.checkout`]) and that checkout's working
--- database does not record the tool as it stands, or the tool is unsettled
--- ([`fresh_tool.unsettled`]): any other tool, a release among them, holds itself to no
--- checkout, and a fresh one has nothing to rebuild, and that check returns nil for both.
function stale.checkout_exit(argv: {string}, root: string): integer?
  local entered = in_page(argv, root)
  if entered ~= nil then return entered end
  local fresh_tool = require("internal.build.fresh_tool")
  local home = fresh_tool.checkout()
  if home == nil then
    return nil
  end
  -- reboot's own check returns nil here too, after the lock and re-entry checks, which only ever return nil; it is
  -- not marked held, so a later reboot.stale_exit in this process reads the database again.
  if fresh_tool.reads_fresh(home) and not fresh_tool.unsettled() then
    return nil
  end
  return require("internal.build.reboot").checkout_exit(argv, root)
end

--- Says on standard error where a run that holds the tool to no tree (`--version`, `-e`, `-`) uses a tool older than the
--- checkout it was built from ([`fresh_tool.stale_note`]). It reads and rebuilds nothing, and loads no
--- internal.build.reboot; a release, which records no checkout, reads nothing here.
function stale.say_if_stale()
  if require("cosmic.store").meta("built_from") == nil then return end
  local note = require("internal.build.fresh_tool").stale_note()
  if note ~= nil then log:complain(note) end
end

return stale
