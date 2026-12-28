--- Holds providers registered by [`cmd/cosmic/dispatch.tl`] for the texts that `cosmic help` prints and for the
--- tool's verbs. The `fix` verb uses the help texts to check their references ([`internal.build.docs_checks`]'
--- `references`). Dispatch registers the providers when it loads, because dispatch already reaches `fix` through
--- [`cmd/cosmic/verb_list.tl`], so `fix` requiring dispatch would create an import cycle.
---
--- This is a separate module that requires no runtime code (only [`cosmic.doc`]'s types). That way, loading dispatch,
--- which every `cosmic -e` and `--standalone` run pays for, does not load any of the checks. The tool's verbs are
--- registered here the same way so [`internal.build.docs`] can list them as commands and the checks can know their
--- names. The verbs live under cmd/cosmic/, which no module in internal/build/ may require.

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

--- Providers for the `cosmic help` texts and the tool's verbs, set by [`provide`] and [`provide_verbs`].
local record Provided
  mut source?: function(): {string: string}
  mut verbs?: function(): HelpSource.Verbs
end

local provided: Provided = {}

--- Registers `made_by` as the provider of `cosmic help` texts for [`texts`].
function HelpSource.provide(made_by: function(): {string: string})
  provided.source = made_by
end

--- Returns the texts that `cosmic help` prints, keyed by topic (`""` for the index, `exit`, and each verb name), for
--- `references` to check. Returns nil and an error message if [`cmd/cosmic/dispatch.tl`] has not yet loaded and
--- called [`provide`].
function HelpSource.texts(): {string: string}?, string
  local source = provided.source
  if source == nil then
    return nil, "cmd.cosmic.dispatch has not provided the texts of `cosmic help`"
  end
  return source(), ""
end

--- Registers `made_by` as the provider of the tool's verbs for [`verbs`].
function HelpSource.provide_verbs(made_by: function(): HelpSource.Verbs)
  provided.verbs = made_by
end

--- Returns the tool's verbs, or an empty set if [`cmd/cosmic/dispatch.tl`] has not yet loaded and called
--- [`provide_verbs`]. A test of internal/build/ that runs no verb sees an empty set.
function HelpSource.verbs(): HelpSource.Verbs
  local made_by = provided.verbs
  if made_by == nil then
    return { order = {}, commands = {} }
  end
  return made_by()
end

return HelpSource
