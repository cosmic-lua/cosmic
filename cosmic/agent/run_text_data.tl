--- Data that the `run` tool description (cosmic/agent/tools.tl) passes to its template, `run_text.tmpl`. Kept in a
--- separate module so the template can import it without a cycle.

local record RunTextData
  --- What `run_text.tmpl` renders.
  record Text
    --- How many KB of a program's output are shown at its start and at its end.
    kb: integer
    --- What sessions.db holds, for Host.history.
    tables: string
    --- Whether a snippet may run programs (--commands): only then is Host.bash named.
    commands: boolean
  end
end

return RunTextData
