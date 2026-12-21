--- What a test of a bare verb (cmd/cosmic) runs it with, in this process: its command line, and an Io
--- ([`bare.Io`]) that keeps what it writes. A verb whose Io asks for more (standard input, files, the clock)
--- takes `out` and `err` from the writers given, and its test stands in for the rest:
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

  --- What a verb's run answered and wrote.
  record Ran
    --- The exit status its run returned.
    code: integer
    --- What it wrote to standard output, as it wrote it ("" where it wrote none).
    out: string
    --- Its complaint lines, each ended by "\n", as standard error shows them ("" where it wrote none).
    err: string
  end

  --- How [`bare_fixture.capture`] stands in for standard output.
  record Options
    --- Why each write to standard output fails (a full disk, a closed pipe): nil where every write goes.
    out_fails?: string
  end
end

--- The command line of `verb` with `words` after it, as a verb's run takes it.
function bare_fixture.argv(verb: string, words: {string}): {string}
  local argv: mut {string} = { verb }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  return argv
end

--- Runs `run` with writers that keep what it writes, and returns what it answered and wrote.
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
