--- The always-on dialect for every template, with or without `{{use}}`. It refuses slots (with or without a `data-`
--- prefix) in htmx attributes that run their value as script, read it as JSON that may run, or open a socket to a URL
--- no slot rule can follow. `{{use htmx}}` replaces the JSON attribute rules with a slot that takes a `SafeJson`, and
--- replaces `hx-trigger` with a slot that takes a `SafeTrigger`. All other refusals stay. Private to
--- [`cosmic.template`].

local types = require("cosmic.template.types")

local SCRIPT <const>: types.Rule = { class = "refused", why = "would be script: htmx runs it as JavaScript" }

local JSON <const>: types.Rule = { class = "refused",
  why = "is JSON that htmx may also run as JavaScript (with a 'js:' prefix); {{use htmx}} takes a JSON slot there " ..
    "(an Html.json value), and without it the slot is refused" }

-- A trigger's `[filter]` is a JavaScript expression, so no text from data
-- is safe in one.
local TRIGGER <const>: types.Rule = { class = "refused",
  why = "would be a trigger, whose '[filter]' htmx runs as JavaScript; {{use htmx}} takes a whole one there " ..
    "(made by Htmx.trigger), and without it the slot is refused" }

local def: types.Def = {
  name = "html",
  targets = "2.0.11",
  exact = {
    -- Removed from the htmx docs of 2.x but still read, and evaluated by
    -- default, by htmx 2.0.11 (getHXVarsForElement).
    ["hx-vars"] = SCRIPT,
    ["hx-vals"] = JSON,
    ["hx-headers"] = JSON,
    ["hx-request"] = JSON,
    ["hx-trigger"] = TRIGGER,
    -- The legacy form of htmx-ext-ws 2.0.2 (`hx-ws="connect:URL"`) opens a socket to a URL after a prefix no slot
    -- rule can follow. A page that loads the extension reads it with or without `{{use htmx}}`, so every template
    -- refuses it. Use ws-connect instead.
    ["hx-ws"] = { class = "refused",
      why = "is the legacy WebSocket form, whose URL follows 'connect:'; use ws-connect" },
  },
  prefixes = {
    -- `hx-on:click`, `hx-on::after-request`, `hx-on--after-request` and the
    -- older `hx-on`: the wildcard `hx-on` family (processHxOnWildcard).
    { prefix = "hx-on", rule = SCRIPT },
  },
  families = { "hx-" },
  plain = {},
}

return def
