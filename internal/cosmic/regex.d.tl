-- Regular expressions as the core compiles and runs them: a Pike VM
-- whose time is linear in the text, for every pattern. [`cosmic.regex`]
-- is the interface; this is its binding.
--- @kind binding

local record regex
  -- A compiled pattern.
  record Program
    userdata

    -- Whether there is a match at or after byte `init` (1-based;
    -- negative counts from the end; 1 by default). Raises on a text of
    -- 2 GiB or more.
    test: function(Program, text: string, init?: integer): boolean
    -- The first match at or after byte `init`, or nil: its start and
    -- stop (1-based, inclusive) and, where the pattern has groups, the
    -- start and stop of each group from group 1, 0 for both of a group
    -- that took no part. An empty match at the 0-based offset `after` is
    -- passed over (-1, the default, passes over none).
    exec: function(Program, text: string, init?: integer, after?: integer): integer?, integer, {integer}?
    -- A function that returns the next match at or after byte `init` at
    -- each call, as `exec` returns it, none overlapping, and nil after the
    -- last; an empty match where the one before it ended is passed over.
    each: function(Program, text: string, init?: integer): function(): integer?, integer, {integer}?
  end

  -- The program of `pattern` under `flags` (any of i, m, s, u, x), its
  -- group count and its group numbers by name; or nil, a message and
  -- the 1-based byte of the pattern the message is about. Raises on an
  -- unknown flag.
  compile: function(pattern: string, flags?: string): (Program, integer, {string: integer})
    | (nil, string, integer)
end

return regex
