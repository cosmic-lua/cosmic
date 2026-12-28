--- @public
--- Keeps a long `cosmic agent` conversation within the model's context limit. Before a request would exceed
--- [`Compaction.at`] tokens (three fifths of the model's known context, capped at 150k, or lower if higher pricing
--- starts earlier), the model summarizes the conversation in a separate request ([`Provider.summary`]). The summary
--- covers everything except the newest step (the last prompt, or the last calls and their results) and is stored as a
--- compaction block message. Later requests send that summary first in place of the messages it covers, followed by
--- the newest step and anything added since. Each later summary covers the previous one.
---
--- If the conversation leaves no room for a 16000-token summary (8000 for a small context), or if a summary is
--- refused or truncated, the summary covers fewer of the oldest steps and the next request sends the rest whole. If
--- that still does not fit, either by local count or by provider rejection, further summaries each cover the previous
--- summary and the steps after it. If a too-long refusal names a smaller context, the session adopts that limit while
--- it keeps the same model. If the refusal names no limit, the assumed context is lowered for that turn so the next
--- request asks for a shorter reply. A single step that leaves no room for a summary still fails with the provider's
--- error.
---
--- What a summary leaves out is still in sessions.db, where
--- Host.history in run finds it.

local record Compaction
  --- The prompt sent to the model when requesting a summary.
  ASK: string
  --- The prefix prepended to a summary when a request sends it as a user message.
  SUMMED_UP: string
  --- Returns the token threshold at which the conversation is summarized. When `context` is set, this is three fifths
  --- of `context` (leaving room for a large tool result and the reply), capped at 150000; when `context` is nil, it
  --- uses `unknown`. If `step` is set (the token count where higher pricing begins), the result is capped at nine
  --- tenths of `step`.
  at: function(unknown: integer, context?: integer, step?: integer): integer
end

Compaction.ASK = "The conversation so far is about to be replaced by your summary of it, so that it can go " ..
  "on past the model's context. Write that summary now, for yourself, with no tool calls: the task and what the " ..
  "user asked for, in their words where they matter; what is done and how; the files, names, commands and " ..
  "results that the rest of the work needs; what failed and why; and what is left to do next. What comes after this " ..
  "point is kept whole beside your summary. Leave out what no longer matters."
Compaction.SUMMED_UP = "The conversation before this point was replaced by this summary of it:\n\n"

--- The maximum token threshold before summarizing, regardless of the model's context size.
local MOST <const> = 150000

--- Returns the token threshold at which the conversation is summarized.
function Compaction.at(unknown: integer, context?: integer, step?: integer): integer
  local most = if context ~= nil then math.min((context * 3) // 5, MOST) else unknown end
  -- Nine tenths leaves margin because the next request's token count is only an estimate.
  return if step ~= nil then math.min(most, (step * 9) // 10) else most end
end

return Compaction
