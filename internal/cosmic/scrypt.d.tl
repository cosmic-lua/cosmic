-- scrypt (RFC 7914) in steps of about a millisecond, as the core runs it for [`cosmic.password`].
--- @kind binding

local type Failure = require("cosmic.failure")

local record scrypt
  -- One password's hash under way. It holds 128 * r * (N + p + 2) bytes until it is finished, closed or collected.
  record Run
    userdata

    -- Mixes for about a millisecond: the 32-byte key once all is mixed, when the run is finished, and nil before.
    -- Raises on a finished run.
    step: function(Run): string?
    -- `local run <close> = ...`: gives the memory back, and the run is finished.
    __close: function(Run, any)
  end

  -- A run that has mixed nothing yet, or nil and a Failure where the system refuses its memory. N is 2^log2_n, 2^1 to
  -- 2^24 and under 2^(16r); r is 1 to 32 and p 1 to 64. Raises outside them.
  start: function(password: string, salt: string, log2_n: integer, r: integer, p: integer): (Run) | (nil, Failure)
end

return scrypt
