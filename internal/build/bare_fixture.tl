--- Test fixture for running a bare verb (cmd/cosmic) in-process with a command line and a capturing [`bare.Io`]. A
--- verb whose `Io` needs more (standard input, files, the clock) takes `out` and `err` from the given writers, and
--- the test supplies the rest:
---
---     local ran = bare_fixture.capture(function(io: bare_fixture.Writers): integer
---       return qr.run(bare_fixture.argv("qr", words), { out = io.out, err = io.err, stdin = bare.stdin_of(text) })
---     end)
---     assert(ran.code == 0 and ran.err == "", ran.err)

local record bare_fixture
  --- The two writers of a [`bare.Io`], which a verb's own Io takes. A record, not the interface: a test builds its
  --- verb's Io from them.
  record Writers
    --- Writes to standard output, as given.
    out: function(text: string): boolean, string
    --- Writes one complaint line, without its newline.
    err: function(line: string)
  end

  --- What a verb's run returned and wrote.
  record Ran
    --- The exit status its run returned.
    code: integer
    --- Bytes written to standard output as written, or "" if nothing was written.
    out: string
    --- Complaint lines, each ending with "\n" as shown on standard error, or "" if nothing was written.
    err: string
  end

  --- How [`bare_fixture.capture`] stands in for standard output.
  record Options
    --- Error message returned by every write to standard output (such as a full disk or closed pipe), or nil if
    --- writes succeed.
    out_fails?: string
  end
end

--- Returns an argument list starting with `verb` followed by `words`, as a verb's `run` expects.
function bare_fixture.argv(verb: string, words: {string}): {string}
  local argv: mut {string} = { verb }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  return argv
end

--- Runs `run` with writers that capture its output, and returns its exit status and captured output.
function bare_fixture.capture(run: function(io: bare_fixture.Writers): integer, options?: bare_fixture.Options): bare_fixture.Ran
  local fails = options and options.out_fails
  local out: mut {string} = {}
  local err: mut {string} = {}
  local code = run({
    out = function(text: string): boolean, string
      if fails ~= nil then return false, fails end
      out[#out + 1] = text
      return true, ""
    end,
    err = function(line: string) err[#err + 1] = line .. "\n" end,
  })
  return { code = code, out = table.concat(out), err = table.concat(err) }
end

return bare_fixture
