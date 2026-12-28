--- A project's own `internal/build/artifact.tl`, as the retained-prefix probe (test/portable/probe.tl) finds it beside the
--- runtime's: the runtime carries `internal.build.artifact` itself and must load its own, which holds the retained-prefix
--- capability, in place of this row. The probe's one call into the row returns a failure that names it, so a runtime
--- that loaded it fails the probe.
local record artifact
end

--- Fails, saying that the project's row was loaded, which no runtime's module does.
function artifact.trusted_prefix(): string?, string
  return nil, "the project's row of internal.build.artifact was loaded, not the runtime's"
end

return artifact
