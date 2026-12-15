--- Where [`cmd/cosmic/dispatch.tl`] leaves what makes the texts `cosmic help`
--- prints, for the `fix` verb's checks of what those texts refer to
--- ([`internal.build.docs_checks`]' `references`). Dispatch sets it as it loads:
--- it reaches `fix` through [`cmd/cosmic/verb_list.tl`], so `fix` requiring
--- dispatch would close a cycle of imports. A module of its own, requiring
--- no code (only [`cosmic.doc`]'s types), so dispatch's own load -- which every `cosmic -e` and
--- `--standalone` run pays -- loads none of the checks to set it. The
--- tool's verbs are left here the same way, for [`internal.build.docs`] to show
--- them as commands and for the checks to know their names: they are
--- the program's, under cmd/cosmic/, which no module of internal/build/ may require.

local type Doc = require("cosmic.doc")

local record HelpSource
  --- The tool's verbs as dispatch names them, set by [`provide_verbs`].
  record Verbs
    --- Every verb, in the order `cosmic help` prints them.
    order: {string}
    --- Each verb as a command of a [`Doc.View`]: documented by its
    --- module's overview, with its options as data.
    commands: {Doc.Command}
  end
end

--- What makes the texts `cosmic help` prints and the verbs, set by
--- [`provide`] and [`provide_verbs`].
local record Provided
  mut source?: function(): {string: string}
  mut verbs?: function(): HelpSource.Verbs
end

local provided: Provided = {}

--- Names what makes the texts `cosmic help` prints, for [`texts`].
function HelpSource.provide(made_by: function(): {string: string})
  provided.source = made_by
end

--- What `cosmic help` prints, by what asks for it: `""` the index,
--- `exit`, and each verb's own; the input `references` reads help from.
--- Nil and why until [`cmd/cosmic/dispatch.tl`] has loaded and called
--- [`provide`].
function HelpSource.texts(): {string: string}?, string
  local source = provided.source
  if source == nil then
    return nil, "cmd.cosmic.dispatch has not provided the texts of `cosmic help`"
  end
  return source(), ""
end

--- Names what makes the tool's verbs, for [`verbs`].
function HelpSource.provide_verbs(made_by: function(): HelpSource.Verbs)
  provided.verbs = made_by
end

--- The tool's verbs, or none until [`cmd/cosmic/dispatch.tl`] has loaded
--- and called [`provide_verbs`]: a test of internal/build/ that runs no verb sees none.
function HelpSource.verbs(): HelpSource.Verbs
  local made_by = provided.verbs
  if made_by == nil then
    return { order = {}, commands = {} }
  end
  return made_by()
end

return HelpSource
