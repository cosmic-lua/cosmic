--- @public
--- How `cosmic agent` keeps a long conversation within what its model
--- takes: before a request that would read past [`Compaction.at`] tokens
--- (three fifths of the model's context where the provider says it, at
--- most 150k, and fewer where the model's prices rise before that), the model sums up the
--- conversation, by a request of its own ([`Provider.summary`]). The
--- summary covers all but the newest step (the last prompt, or the last
--- calls and their results), is kept as a message of its own, a
--- compaction block, and each request after it sends it first, in place
--- of what it covers, then that step and what came since, as they were.
--- A later summary covers the one before it.
---
--- Where the conversation leaves no room in the context for a summary of
--- 16000 tokens (8000 of a small one), or a summary was refused or cut
--- off, it covers fewer of the oldest steps, and the next request sends
--- the rest whole. Where that does not fit either, by the count here or
--- as the provider says, further summaries each cover the one before and
--- the steps after it. A refusal as too long that names a smaller context
--- is taken at its word while the session keeps its model, and one that
--- names none lowers what is taken for the context for that turn, so the
--- next request asks for a shorter reply. A step that leaves no room for
--- a summary of it in the context still fails, with the provider's own
--- words.
---
--- What a summary leaves out is still in sessions.db, where
--- Host.history in run finds it.

local record Compaction
  --- What a request for a summary asks the model.
  ASK: string
  --- What comes before a summary, where a request sends it as the user's words.
  SUMMED_UP: string
  --- How many tokens a request may read before the model sums up the conversation, where it takes `context` tokens:
  --- three fifths of them, which leaves room for a large tool result and the reply, and at most 150000; `unknown` where
  --- `context` is nil. Fewer where a request of `step` tokens is one of higher prices: nine tenths of it.
  at: function(unknown: integer, context?: integer, step?: integer): integer
end

Compaction.ASK = "The conversation so far is about to be replaced by your summary of it, so that it can go " ..
  "on past the model's context. Write that summary now, for yourself, with no tool calls: the task and what the " ..
  "user asked for, in their words where they matter; what is done and how; the files, names, commands and " ..
  "results that the rest of the work needs; what failed and why; and what is left to do next. What comes after this " ..
  "point is kept whole beside your summary. Leave out what no longer matters."
Compaction.SUMMED_UP = "The conversation before this point was replaced by this summary of it:\n\n"

--- The most tokens a request reads before the conversation is summed up, however many the model takes.
local MOST <const> = 150000

--- How many tokens a request may read before the model sums up the conversation.
function Compaction.at(unknown: integer, context?: integer, step?: integer): integer
  local most = if context ~= nil then math.min((context * 3) // 5, MOST) else unknown end
  -- Nine tenths: what the next request reads is known only about.
  return if step ~= nil then math.min(most, (step * 9) // 10) else most end
end

return Compaction
