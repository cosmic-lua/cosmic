--- Proves the Reader/Writer constructors read and write exactly what
--- they are given, in bounded chunks, and that failures propagate.

local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Bench = require("cosmic.bench")
local Rand = require("cosmic.rand")

--- A plain-table stand-in for a [`cosmic.compress`] codec.
local record Fake is Stream.Transform
  pending: function(Fake): boolean
  update: function(Fake, chunk: string, max_bytes?: integer): (string) | (nil, Failure)
  finish: function(Fake): (string) | (nil, Failure)
  done?: function(Fake): boolean
  rest?: function(Fake): string
end

local record Split
  text: string
  lines: {string}
end

local record Rest
  text: string
  count: integer
  want: string
end

local function drain(reader: Stream.Reader, max_bytes?: integer): string
  local parts: mut {string} = {}
  while true do
    local chunk, trouble = reader:read(max_bytes)
    assert(trouble == nil, tostring(trouble))
    if chunk == false then break end
    parts[#parts + 1] = chunk
  end
  return table.concat(parts)
end

local function test_from_string_reads_the_whole_thing_and_then_eof()
  local r = Stream.from_string("hello world")
  assert(drain(r) == "hello world")
  local chunk, _ = r:read()
  assert(chunk == false)
end

local function test_from_string_honors_max_bytes()
  local r = Stream.from_string("abcdefgh")
  assert(Test.chunk(r, 3) == "abc")
  assert(Test.chunk(r, 3) == "def")
  assert(Test.chunk(r, 3) == "gh")
  local chunk, _ = r:read(3)
  assert(chunk == false)
end

--- With a chunk, no read returns more than it, with a `max_bytes` or
--- without, and a smaller `max_bytes` is still honored; a skip goes past
--- bytes as it does with none, and a chunk below 1 raises.
local function test_from_string_with_a_chunk_reads_at_most_the_chunk()
  local r = Stream.from_string("abcdefgh", 3)
  assert(Test.chunk(r) == "abc")
  assert(Test.chunk(r, 100) == "def")
  assert(Test.chunk(r, 1) == "g")
  assert(Stream.skip(r, 1))
  local chunk, _ = r:read()
  assert(chunk == false)
  Test.raises(function() Stream.from_string("x", 0) end, "not at least 1")
end

local function test_from_string_empty_is_immediate_eof()
  local r = Stream.from_string("")
  local chunk, _ = r:read()
  assert(chunk == false)
end

local function test_from_string_refuses_a_skip_so_large_it_would_wrap()
  local r = Stream.from_string("abcdefgh")
  assert(Test.chunk(r, 2) == "ab")
  assert(r.skip ~= nil)
  local skipped, why = r:skip(math.maxinteger)
  assert(skipped == nil and tostring(why) ~= "", why)
  local chunk, _ = r:read()
  assert(chunk == false)
end

local function test_from_string_reads_the_rest_for_a_read_so_large_it_would_wrap()
  local r = Stream.from_string("abcdefgh")
  assert(Test.chunk(r, 2) == "ab")
  local rest, trouble = r:read(math.maxinteger)
  assert(rest == "cdefgh", tostring(rest) .. " " .. tostring(trouble))
  local after, _ = r:read()
  assert(after == false)
end

local function test_from_string_refuses_a_negative_skip()
  local r = Stream.from_string("abcdefgh")
  assert(Test.chunk(r, 4) == "abcd")
  assert(r.skip ~= nil)
  local skipped, why = r:skip(-2)
  assert(skipped == nil and tostring(why) ~= "", why)
  assert(Test.chunk(r, 1) == "e")
end

local function test_open_reads_a_file_and_closes_at_eof(tmp: string)
  local path = tmp .. "/data"
  assert(Fs.write(path, "some file contents"))
  local r = assert(Stream.open(path))
  assert(drain(r, 5) == "some file contents")
  -- a second read past eof is fine and stays eof
  local chunk, _ = r:read()
  assert(chunk == false)
end

local function test_open_missing_file_fails(tmp: string)
  local r, trouble = Stream.open(tmp .. "/missing")
  assert(r == nil and tostring(trouble):find(tmp, 1, true) ~= nil)
end

local function test_from_fd_does_not_close_the_descriptor(tmp: string)
  local path = tmp .. "/data"
  assert(Fs.write(path, "xyz"))
  local opened = assert(Fs.open_read(path))
  local r = Stream.from_fd(opened.fd)
  assert(drain(r) == "xyz")
  -- the descriptor is still open: reading again from the start works
  assert(opened:close())
end

local function test_limit_stops_early_and_leaves_the_rest_unread()
  local underlying = Stream.from_string("0123456789")
  local limited = Stream.limit(underlying, 4)
  assert(drain(limited) == "0123")
  local chunk, _ = limited:read()
  assert(chunk == false)
  -- the underlying reader picks up right where the limit left off
  assert(drain(underlying) == "456789")
end

local function test_limit_tolerates_underlying_ending_early()
  local underlying = Stream.from_string("ab")
  local limited = Stream.limit(underlying, 10)
  assert(drain(limited) == "ab")
end

local function test_read_exact_reads_precisely_that_many_bytes()
  local r = Stream.from_string("abcdefgh")
  local chunk, trouble = Stream.read_exact(r, 5)
  assert(chunk == "abcde" and trouble == nil)
  assert(Test.chunk(r) == "fgh")
end

local function test_read_exact_fails_short_of_the_target()
  local r = Stream.from_string("abc")
  local chunk, trouble = Stream.read_exact(r, 5)
  assert(chunk == nil and tostring(trouble):find("wanted 5", 1, true) ~= nil)
end

local function test_read_exact_of_zero_never_touches_the_reader()
  local r = Stream.from_string("")
  local chunk, trouble = Stream.read_exact(r, 0)
  assert(chunk == "" and trouble == nil)
end

local function test_read_at_most_reports_a_stream_that_goes_on_past_n()
  local function read(text: string, n: integer): string, boolean
    local data, over = Stream.read_at_most(Stream.from_string(text, 2), n)
    assert(data ~= nil, tostring(over))
    return data, over == true
  end
  for _, n in ipairs({ 4, 3, math.maxinteger }) do
    local whole, over = read("abc", n)
    assert(whole == "abc" and not over, whole)
  end
  local data, over = read("abc", 2)
  assert(data == "ab" and over, data)
  data, over = read("abc", 0)
  assert(data == "" and over, data)
  local source = Stream.from_string("abcdef")
  assert(Stream.read_at_most(source, 2))
  assert(Stream.read_all(source) == "def", "read more than one byte past n")
end

local function test_read_all_concatenates_every_chunk()
  local r = Stream.from_string("abc")
  assert(assert(Stream.read_all(r)) == "abc")
end

local function test_to_fd_writes_without_closing(tmp: string)
  local path = tmp .. "/out"
  local file = assert(Fs.open_write(path))
  local w = Stream.to_fd(file.fd)
  assert(w:write("hello "))
  assert(w:write("world"))
  assert(w:close())
  assert(file:close())
  assert(assert(Fs.read(path)) == "hello world")
end

--- A write after a close says the writer is closed, whichever writer it is,
--- and a read of a closed reader says the reader is.
local function test_a_closed_writer_and_a_closed_reader_say_which_they_are(tmp: string)
  local opened = assert(Fs.open_write(tmp .. "/closed"))
  local collected = Stream.collect()
  local codec: Fake = {
    pending = function(_self: Fake): boolean return false end,
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      return chunk
    end,
    finish = function(_self: Fake): (string) | (nil, Failure) return "" end,
  }
  local transformed = Stream.transform_writer(Stream.collect(), codec)
  local hashing = assert(Stream.hashing("sha256"))
  local writers: {Stream.Writer} = { collected, Stream.to_fd(opened.fd), hashing, transformed }
  for i, w in ipairs(writers) do
    assert(w:close())
    local ok, why = w:write("x")
    assert(not ok and tostring(why):find("stream: the writer is closed", 1, true) == 1, tostring(i) .. ": " .. tostring(why))
  end
  assert(opened:close())
  local reader = Stream.from_string("abc")
  assert(reader:close())
  local data, why = reader:read()
  assert(data == nil and tostring(why) == "stream: the reader is closed", why)
end

local function test_create_renames_into_place_only_on_close(tmp: string)
  local path = tmp .. "/target"
  local w = assert(Stream.create(path))
  assert(w:write("first "))
  assert(w:write("second"))
  -- nothing at the destination until close
  assert(not assert(Fs.status(path)).exists)
  assert(w:close())
  assert(assert(Fs.read(path)) == "first second")
end

local function test_create_leaves_no_temp_file_when_write_fails(tmp: string)
  local path = tmp .. "/target"
  local real_write = sys.write
  sys.write = function(_fd: integer, _data: string): (integer) | (nil, string, integer) -- checked: field_fixed
    return nil, "injected failure", 0
  end
  local w = assert(Stream.create(path))
  -- Large enough to be written at once, not held back.
  local ok, why = w:write(("data"):rep(25000))
  sys.write = real_write -- checked: field_fixed
  assert(not ok and tostring(why) == path .. ": injected failure", why)
  local closed, trouble = w:close()
  assert(not closed and trouble == why, trouble)
  assert(not assert(Fs.status(path)).exists)
  local left = assert(Fs.list(tmp))
  assert(#left == 0, table.concat(left, ","))
end

local function test_collect_drops_what_it_holds_at_an_abort_but_not_after_a_close()
  local dropped, kept = Stream.collect(), Stream.collect()
  assert(dropped:write("a"))
  assert(dropped:abort())
  assert(dropped:result() == "")
  assert(kept:write("a"))
  assert(kept:close())
  assert(kept:abort())
  assert(kept:result() == "a")
end

local function test_collect_gathers_every_write()
  local c = Stream.collect()
  assert(c:write("a"))
  assert(c:write("b"))
  assert(c:write("c"))
  assert(c:result() == "abc")
  assert(c:close())
end

local function test_transform_applies_a_fake_codec_across_chunk_boundaries()
  -- A fake codec that upper-cases everything it sees, splitting its
  -- own output oddly to prove the transform Reader does not assume
  -- one chunk in yields one chunk out.
  local pending: string = ""
  local codec: Fake = {
    pending = function(_self: Fake): boolean return false end,
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      pending = pending .. chunk:upper()
      local out = pending:sub(1, 1)
      pending = pending:sub(2)
      return out
    end,
    finish = function(_self: Fake): (string) | (nil, Failure)
      return pending
    end,
    done = function(_self: Fake): boolean
      return pending == ""
    end,
    rest = function(_self: Fake): string
      return pending
    end,
  }
  local underlying = Stream.from_string("hello world")
  local transformed = Stream.transform(underlying, codec)
  assert(drain(transformed) == "HELLO WORLD")
end

local function test_transform_writer_flushes_the_codec_on_close()
  local held: string = ""
  local codec: Fake = {
    pending = function(_self: Fake): boolean return false end,
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      held = held .. chunk
      return ""
    end,
    finish = function(_self: Fake): (string) | (nil, Failure)
      return held
    end,
    done = function(_self: Fake): boolean
      return true
    end,
    rest = function(_self: Fake): string
      return ""
    end,
  }
  local c = Stream.collect()
  local w = Stream.transform_writer(c, codec)
  assert(w:write("ab"))
  assert(w:write("cd"))
  assert(c:result() == "")
  assert(w:close())
  assert(c:result() == "abcd")
end

local function test_transform_writer_drains_a_decoder_in_bounded_writes()
  -- 16 MiB of zeros compresses to a few KiB; a writer that never
  -- drained `pending()` would hand all 16 MiB to `finish` at close.
  local plain_size = 16 * 1024 * 1024
  local packed = assert(Compress.encode("zlib", string.rep("\0", plain_size)))
  local total: integer = 0
  local largest: integer = 0
  local sink: Stream.Writer = { -- checked: literal_shape
    write = function(_s: Stream.Writer, d: string): (true) | (nil, Failure)
      total = total + #d
      if #d > largest then largest = #d end
      return true
    end,
    close = function(_s: Stream.Writer): (true) | (nil, Failure) return true end,
    abort = function(_s: Stream.Writer): (true) | (nil, Failure) return true end,
  }
  local w = Stream.transform_writer(sink, (assert(Compress.decoder("zlib"))))
  assert(w:write(packed))
  assert(w:close())
  assert(total == plain_size, tostring(total))
  assert(largest <= 1024 * 1024, "one write of " .. tostring(largest) .. " bytes")
end

local function test_transform_serves_small_reads_from_one_large_batch()
  -- A codec that hands back its entire input as one batch on the
  -- first update, then nothing more. Re-slicing the whole remaining
  -- batch on every read (`pending = pending:sub(want + 1)`) would be
  -- quadratic for small reads; reads of any size must still see the
  -- batch intact and in order.
  local given: boolean = false
  local codec: Fake = {
    pending = function(_self: Fake): boolean return false end,
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      if given then return "" end
      given = true
      return chunk
    end,
    finish = function(_self: Fake): (string) | (nil, Failure)
      return ""
    end,
    done = function(_self: Fake): boolean
      return given
    end,
    rest = function(_self: Fake): string
      return ""
    end,
  }
  local big = string.rep("0123456789", 5000) -- 50,000 bytes, under the
    -- 64 KiB the transform Reader pulls from `underlying` at once, so
    -- the whole thing reaches the codec, and this Reader, in one batch
  local underlying = Stream.from_string(big)
  local transformed = Stream.transform(underlying, codec)
  local out = drain(transformed, 7) -- an odd small size, on purpose
  assert(out == big, "length " .. tostring(#out))
end

local function test_a_codec_error_is_sticky_rather_than_a_later_false_eof()
  local inflater = assert(Compress.decoder("gzip"))
  local r = Stream.transform(Stream.from_string(string.rep("x", 100)), inflater)
  local first, trouble = r:read()
  assert(first == nil)
  for _ = 1, 3 do
    local again, again_trouble = r:read()
    assert(again == nil and tostring(again_trouble) == tostring(trouble), again_trouble)
  end
end

local function test_a_truncated_compressed_stream_fails_at_its_end_every_time()
  local deflater = assert(Compress.encoder("gzip"))
  local packed = assert(deflater:update("hello, world")) .. assert(deflater:finish())
  local inflater = assert(Compress.decoder("gzip"))
  local r = Stream.transform(Stream.from_string(packed:sub(1, #packed - 4)), inflater)
  local parts: mut {string} = {}
  local trouble = ""
  while true do
    local chunk, why = r:read()
    if chunk == nil then
      trouble = tostring(why)
      break
    end
    if chunk == false then break end
    parts[#parts + 1] = chunk
  end
  assert(trouble ~= "", "a truncated gzip stream ended cleanly")
  local again, again_trouble = r:read()
  assert(again == nil and tostring(again_trouble) == trouble, again_trouble)
end

local function test_a_file_reader_skips_by_seeking_and_refuses_to_pass_the_end(tmp: string)
  local path = tmp .. "/f"
  assert(Fs.write(path, "0123456789"))
  local r = assert(Stream.open(path))
  assert(r.skip ~= nil)
  assert(r:skip(3))
  assert(Test.chunk(r, 2) == "34")
  assert(Stream.skip(r, 2))
  assert(Test.chunk(r) == "789")
  local skipped, trouble = r:skip(1)
  assert(not skipped and tostring(trouble):find("end", 1, true) ~= nil, trouble)
  assert(r:close())
end

local function test_prepend_yields_the_prefix_then_the_reader()
  local r = Stream.prepend("abc", Stream.from_string("defg"))
  assert(Test.chunk(r, 2) == "ab")
  assert(Test.chunk(r) == "c")
  assert(Test.chunk(r, 3) == "def")
  assert(Test.chunk(r) == "g")
  local done, trouble = r:read()
  assert(done == false, trouble)
  assert(r:close())
  local none, _ = r:read()
  assert(none == nil)
end

--- A `max_bytes` below 1 raises from every Reader of the module, naming
--- the count, rather than read as the end of the stream: it is no read of
--- nothing that a caller could take for the end.
local function test_every_reader_raises_on_a_max_bytes_below_one(tmp: string)
  local path = tmp .. "/data"
  assert(Fs.write(path, "xyz"))
  local file = assert(Fs.open_read(path))
  local codec: Fake = {
    pending = function(_self: Fake): boolean return false end,
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      return chunk
    end,
    finish = function(_self: Fake): (string) | (nil, Failure) return "" end,
  }
  local lines = Stream.lines(Stream.from_string("a\nbc"))
  assert(Test.line(lines) == "a")
  local readers: {string:Stream.Reader} = {
    from_string = Stream.from_string("abc"),
    prepend = Stream.prepend("ab", Stream.from_string("c")),
    limit = Stream.limit(Stream.from_string("abc"), 2),
    transform = Stream.transform(Stream.from_string("abc"), codec),
    from_fd = Stream.from_fd(file.fd),
    rest = lines:rest(),
  }
  for name, reader in pairs(readers) do
    for _, count in ipairs({ 0, -1 }) do
      local message = Test.raises(function() local _, _ = reader:read(count) end,
        "stream: read's max_bytes must be at least 1, got " .. tostring(count))
      assert(message:find("stream_test", 1, true) ~= nil, name .. ": " .. message)
    end
    assert(Test.chunk(reader, 1) ~= "", name)
  end
  assert(file:close())
end

local function test_prepend_of_nothing_is_the_reader_and_close_closes_it()
  local inner = Stream.from_string("xy")
  local r = Stream.prepend("", inner)
  assert(assert(Stream.read_all(r)) == "xy")
  assert(r:close())
  local none, _ = inner:read()
  assert(none == nil)
end

local function test_skip_falls_back_to_reading_for_a_reader_that_cannot_seek()
  local r = Stream.limit(Stream.from_string("abcdef"), 6)
  assert(r.skip == nil)
  assert(Stream.skip(r, 4))
  assert(Test.chunk(r) == "ef")
  local skipped, _ = Stream.skip(Stream.limit(Stream.from_string("ab"), 2), 3)
  assert(not skipped)
end

local function test_a_reader_refuses_reads_after_close(tmp: string)
  local path = tmp .. "/f"
  assert(Fs.write(path, "data"))
  local r = assert(Stream.open(path))
  assert(r:close())
  assert(r:close()) -- idempotent
  local chunk, _ = r:read()
  assert(chunk == nil)
end

--- A file's `sync` goes through the Writer `create` returns, so a caller
--- that wants the bytes durable before the rename asks for it there.
local function test_create_syncs_before_it_closes(tmp: string)
  local path = tmp .. "/target"
  local w = assert(Stream.create(path))
  assert(w:write("kept"))
  assert(w:sync())
  assert(not assert(Fs.status(path)).exists)
  assert(w:close())
  assert(assert(Fs.read(path)) == "kept")
  local missing = tmp .. "/missing/target"
  local made, trouble = Stream.create(missing)
  assert(made == nil and tostring(trouble):find(missing .. ": ", 1, true) == 1, trouble)
end

local function test_create_abort_leaves_neither_the_file_nor_a_temporary(tmp: string)
  local path = tmp .. "/target"
  local w = assert(Stream.create(path))
  assert(w:write("partial"))
  assert(w:abort())
  assert(w:close()) -- a close after abort commits nothing
  assert(not assert(Fs.status(path)).exists)
  local left = assert(Fs.list(tmp))
  assert(#left == 0, table.concat(left, ","))
end

local function test_writers_refuse_writes_after_close(tmp: string)
  local w = assert(Stream.create(tmp .. "/f"))
  assert(w:close())
  assert(w:close()) -- idempotent
  do
    local ok, _ = w:write("late")
    assert(not ok)
  end
  local c = Stream.collect()
  assert(c:close())
  do
    local ok, _ = c:write("late")
    assert(not ok)
  end
  local out = assert(Fs.open_write(tmp .. "/g"))
  local f = Stream.to_fd(out.fd)
  assert(f:close())
  do
    local ok, _ = f:write("late")
    assert(not ok)
  end
  assert(out:close())
end

local function test_copy_moves_everything_and_can_be_capped()
  local c = Stream.collect()
  local n = assert(Stream.copy(Stream.from_string(string.rep("z", 100000)), c))
  assert(n == 100000 and c:result() == string.rep("z", 100000))
  -- A cap is a limited reader and a count, as the doc comment says.
  local capped = Stream.collect()
  local over = assert(Stream.copy(Stream.limit(Stream.from_string("0123456789"), 6), capped))
  assert(over == 6 and over > 5 and capped:result() == "012345")
end

local function test_tee_feeds_a_hashing_writer_beside_the_real_one()
  local Hash = require("cosmic.hash")
  local c = Stream.collect()
  local h = assert(Stream.hashing("sha256"))
  local w = Stream.tee(c, h)
  assert(w:write("hello "))
  assert(w:write("world"))
  assert(w:close())
  assert(c:result() == "hello world")
  assert(assert(h:digest()) == Hash.sha256("hello world"))
  assert(assert(h:digest()) == Hash.sha256("hello world")) -- asking again is fine
  do
    local ok, _ = h:write("more")
    assert(not ok)
  end
end

local function test_hashing_with_a_key_answers_the_hmac_and_none_means_plain()
  local Hash = require("cosmic.hash")
  local algorithms: {Hash.Algorithm} = { "sha256", "sha512", "sha3-256" }
  for _, algorithm in ipairs(algorithms) do
    for _, key in ipairs({ "", "k", string.rep("\xaa", 200) }) do
      local h = assert(Stream.hashing(algorithm, key))
      assert(h:write("hello "))
      assert(h:write("world"))
      assert(assert(h:digest()) == Hash.hmac(algorithm, key, "hello world"), algorithm .. " " .. tostring(#key))
      assert(assert(h:digest()) == Hash.hmac(algorithm, key, "hello world")) -- again
      do
        local ok, _ = h:write("more")
        assert(not ok)
      end
    end
    local plain = assert(Stream.hashing(algorithm, nil))
    assert(plain:write("abc"))
    assert(assert(plain:digest()) == Hash.digest(algorithm, "abc"))
  end
end

local function test_transform_writer_aborts_its_writer_when_the_codec_fails_to_finish(tmp: string)
  local codec: Fake = {
    pending = function(_self: Fake): boolean return false end,
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      return chunk
    end,
    finish = function(_self: Fake): (string) | (nil, Failure)
      return nil, Failure.new("injected finish failure")
    end,
  }
  local path = tmp .. "/out"
  local w = Stream.transform_writer(assert(Stream.create(path)), codec)
  assert(w:write("data"))
  local ok, trouble = w:close()
  assert(not ok and tostring(trouble):find("injected", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(path)).exists)
  local left = assert(Fs.list(tmp))
  assert(#left == 0, table.concat(left, ","))
end

local function test_transform_drains_a_pending_codec_before_feeding_it_more()
  -- A codec that expands each input byte to ten and hands back at most
  -- four bytes per call, like a bounded decoder: it must be asked for
  -- the rest with update("") before it is given new input.
  local held: string = ""
  local codec: Fake = {
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      assert(chunk == "" or held == "", "fed new input while output was pending")
      for i = 1, #chunk do
        held = held .. string.rep(chunk:sub(i, i), 10)
      end
      local out = held:sub(1, 4)
      held = held:sub(5)
      return out
    end,
    pending = function(_self: Fake): boolean return held ~= "" end,
    finish = function(_self: Fake): (string) | (nil, Failure)
      assert(held == "", "finished while output was pending")
      return ""
    end,
  }
  local transformed = Stream.transform(Stream.from_string("abc"), codec)
  assert(drain(transformed) == string.rep("a", 10) .. string.rep("b", 10) .. string.rep("c", 10))
end

--- A Transform that holds nothing back: it upper-cases, and ends with
--- "!".
local function shouting(): Stream.Transform
  local t: Stream.Transform = { -- checked: literal_shape
    update = function(_self: Stream.Transform, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      return chunk:upper()
    end,
    finish = function(_self: Stream.Transform): (string) | (nil, Failure)
      return "!"
    end,
    pending = function(_self: Stream.Transform): boolean return false end,
  }
  return t
end

local function test_a_transform_that_holds_nothing_back_runs_through_every_driver()
  assert(assert(Stream.run(shouting(), "hi")) == "HI!")
  assert(drain(Stream.transform(Stream.from_string("hi"), shouting())) == "HI!")
  local c = Stream.collect()
  local w = Stream.transform_writer(c, shouting())
  assert(w:write("hi"))
  assert(w:close())
  assert(c:result() == "HI!")
end

--- A Writer that keeps what it is given and whether it was closed or
--- aborted, for a test of what a held write lets through.
local class Recorded is Stream.Writer
  mut got: string
  mut ended: string
  --- The byte count at which a write is refused, nil for none.
  limit?: integer

  function write(self, data: string): (true) | (nil, Failure)
    local limit = self.limit
    if limit ~= nil and #self.got + #data >= limit then
      return nil, Failure.of_words("sink full")
    end
    self.got = self.got .. data
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.ended = "closed"
    return true
  end

  function abort(self): (true) | (nil, Failure)
    self.ended = "aborted"
    return true
  end
end

local function recording(limit?: integer): Recorded
  local r: Recorded = { got = "", ended = "", limit = limit }
  return r
end

--- A Transform that upper-cases, refuses a chunk holding "!" at
--- `update`, and at `finish` either ends with "." or, when `cut`,
--- refuses.
local function strict(cut?: boolean): Stream.Transform
  local t: Stream.Transform = { -- checked: literal_shape
    update = function(_self: Stream.Transform, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      if chunk:find("!", 1, true) then return nil, Failure.new("bang") end
      return chunk:upper()
    end,
    finish = function(_self: Stream.Transform): (string) | (nil, Failure)
      if cut == true then return nil, Failure.new("cut short") end
      return "."
    end,
    pending = function(_self: Stream.Transform): boolean return false end,
  }
  return t
end

local function test_transform_writer_hold_releases_a_write_when_the_next_goes_through()
  local out = recording()
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("ab"))
  assert(out.got == "", "a write's output was released at once")
  assert(w:write("cd"))
  assert(out.got == "AB")
  assert(w:write("ef"))
  assert(out.got == "ABCD")
  assert(out.ended == "")
  assert(w:close())
  -- Close commits the last write's output and the codec's own, whole.
  assert(out.got == "ABCDEF." and out.ended == "closed")
end

local function test_transform_writer_hold_counts_writes_not_bytes()
  local out = recording()
  local w = Stream.transform_writer(out, strict(), { hold = 2 })
  assert(w:write("a"))
  assert(w:write("b"))
  assert(out.got == "")
  assert(w:write("c"))
  assert(out.got == "A")
  assert(w:write("d"))
  assert(out.got == "AB")
  assert(w:close())
  assert(out.got == "ABCD.")
end

local function test_transform_writer_hold_writes_nothing_of_a_stream_the_codec_cuts_short()
  local out = recording()
  local w = Stream.transform_writer(out, strict(true), { hold = 1 })
  assert(w:write("ab"))
  local ok, trouble = w:close()
  assert(not ok and tostring(trouble) == "cut short", trouble)
  assert(out.got == "" and out.ended == "aborted")
  -- Without the hold the same run has let its text out before the cut.
  out = recording()
  w = Stream.transform_writer(out, strict(true))
  assert(w:write("ab"))
  assert(out.got == "AB")
  do
    local closed, _ = w:close()
    assert(not closed)
  end
  assert(out.ended == "aborted")
end

local function test_transform_writer_hold_writes_nothing_when_a_write_is_refused()
  local out = recording()
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("ab"))
  local ok, trouble = w:write("c!")
  assert(not ok and tostring(trouble) == "bang", trouble)
  assert(out.got == "", "a refused write released the one before it")
  -- The refusal is kept: later writes and `close` return it, and `close`
  -- aborts the writer without finishing the codec.
  ok, trouble = w:write("de")
  assert(not ok and tostring(trouble) == "bang", trouble)
  ok, trouble = w:close()
  assert(not ok and tostring(trouble) == "bang", trouble)
  assert(out.got == "" and out.ended == "aborted")
end

local function test_transform_writer_hold_keeps_what_an_earlier_write_released()
  local out = recording()
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("ab"))
  assert(w:write("cd"))
  do
    local ok, _ = w:write("!")
    assert(not ok)
  end
  assert(out.got == "AB", out.got)
  do
    local ok, _ = w:close()
    assert(not ok)
  end
  assert(out.got == "AB" and out.ended == "aborted")
end

local function test_transform_writer_hold_is_dropped_by_abort()
  local out = recording()
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("ab"))
  assert(w:abort())
  assert(out.got == "" and out.ended == "aborted")
  local ok, _ = w:write("cd")
  assert(not ok)
end

--- A Writer that refuses the write that brings its text to `limit`
--- bytes or more: for a test of a sink that fails as held output is
--- released.
local function failing_after(limit: integer): Recorded
  return recording(limit)
end

local function test_transform_writer_hold_reports_a_sink_that_fails_as_a_write_is_released()
  local out = failing_after(1)
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("a"))
  local ok, trouble = w:write("bc")
  assert(not ok and tostring(trouble) == "sink full", trouble)
  ok, trouble = w:close()
  assert(not ok and tostring(trouble) == "sink full", trouble)
  assert(out.got == "" and out.ended == "aborted")
end

local function test_transform_writer_hold_reports_a_sink_that_fails_at_the_commit()
  local out = failing_after(3)
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("ab"))
  local ok, trouble = w:close()
  assert(not ok and tostring(trouble) == "sink full", trouble)
  assert(out.got == "" and out.ended == "aborted")
end

local function test_transform_writer_hold_closes_once()
  local out = recording()
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("ab"))
  assert(w:close())
  assert(w:close())
  assert(out.got == "AB.")
  local ok, _ = w:write("cd")
  assert(not ok)
  -- A close that failed returns its failure again.
  w = Stream.transform_writer(recording(), strict(true), { hold = 1 })
  assert(w:write("ab"))
  local _, first = w:close()
  local again, second = w:close()
  assert(again == nil and second == first and tostring(first) == "cut short", second)
end

local function test_transform_writer_hold_reports_a_drain_that_fails_mid_write()
  -- The second call of one write, the drain, refuses.
  local calls: integer = 0
  local t: Stream.Transform = { -- checked: literal_shape
    update = function(_self: Stream.Transform, _chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      calls = calls + 1
      if calls == 2 then return nil, Failure.new("drain failed") end
      return "x"
    end,
    pending = function(_self: Stream.Transform): boolean return true end,
    finish = function(_self: Stream.Transform): (string) | (nil, Failure) return "" end,
  }
  local out = recording()
  local w = Stream.transform_writer(out, t, { hold = 1 })
  local ok, trouble = w:write("ab")
  assert(not ok and tostring(trouble) == "drain failed", trouble)
  assert(out.got == "")
  do
    local closed, _ = w:close()
    assert(not closed and out.ended == "aborted")
  end
end

local function test_transform_writer_hold_does_not_count_an_empty_write()
  local out = recording()
  local w = Stream.transform_writer(out, strict(), { hold = 1 })
  assert(w:write("ab"))
  assert(w:write(""))
  assert(out.got == "", "an empty write released a held one")
  assert(w:close())
  assert(out.got == "AB.")
end

local function test_transform_writer_hold_holds_a_writes_drained_output_as_one()
  -- A decoder's output for one write can take several calls to drain:
  -- all of it is that write's, and none is released before the next.
  local plain = string.rep("\0", 3 << 20)
  local packed = assert(Compress.encode("zlib", plain))
  local out = recording()
  local w = Stream.transform_writer(out, assert(Compress.decoder("zlib")), { hold = 1 })
  assert(w:write(packed))
  assert(out.got == "")
  assert(w:close())
  assert(out.got == plain)
end

local function test_transform_writer_without_a_hold_releases_each_write_at_once()
  for _, opts in ipairs({ {} as Stream.TransformWriterOptions, { hold = 0 } }) do -- checked: cast_refused, literal_needs_type
    local out = recording()
    local w = Stream.transform_writer(out, strict(), opts)
    assert(w:write("ab"))
    assert(out.got == "AB")
    assert(w:close())
    assert(out.got == "AB.")
  end
end

local function test_transform_writer_raises_on_a_hold_that_is_not_a_whole_count()
  local ok, trouble = pcall(Stream.transform_writer, recording(), strict(), { hold = -1 })
  assert(not ok and tostring(trouble):find("hold must be at least 0", 1, true) ~= nil,
    tostring(trouble))
end

local function test_run_drains_a_decoder_that_holds_output_back()
  local plain = string.rep("\0", 3 << 20)
  local packed = assert(Compress.encode("zlib", plain))
  -- A decoder's one call returns at most 1 MiB, so the whole result
  -- takes `update("")` calls past the first.
  assert(assert(Stream.run(assert(Compress.decoder("zlib")), packed)) == plain)
  assert(Stream.run(assert(Compress.encoder("gzip")), ""))
end

local function test_run_bounds_what_it_returns()
  local plain = string.rep("x", 1000)
  local packed = assert(Compress.encode("raw", plain))
  assert(assert(Stream.run(assert(Compress.decoder("raw")), packed, 1000)) == plain)
  local out, trouble = Stream.run(assert(Compress.decoder("raw")), packed, 999)
  assert(out == nil and tostring(trouble) == "stream: output is larger than 999 bytes", trouble)
  -- The bound counts what `finish` returns too, and 0 is a bound.
  out, trouble = Stream.run(shouting(), "", 0)
  assert(out == nil and tostring(trouble) == "stream: output is larger than 0 bytes", trouble)
  assert(assert(Stream.run(shouting(), "", 1)) == "!")
  assert(assert(Stream.run(shouting(), "", 1 << 62)) == "!")
  assert(assert(Stream.run(shouting(), "")) == "!")
end

local function test_run_bounds_output_met_while_draining_a_decoder()
  -- A decoder's first call gives 1 MiB; the bound falls in a later
  -- `update("")`, in the drain loop.
  local packed = assert(Compress.encode("zlib", string.rep("\0", 3 << 20)))
  local out, trouble = Stream.run(assert(Compress.decoder("zlib")), packed, (1 << 20) + 5)
  assert(out == nil and tostring(trouble):find("larger than", 1, true) ~= nil, trouble)
end

local function test_run_answers_a_transform_failure()
  local out, trouble = Stream.run(assert(Compress.decoder("zlib")), "not zlib")
  assert(out == nil and trouble.message ~= "", tostring(trouble))
  local packed = assert(Compress.encode("zlib", "some text to cut"))
  out, trouble = Stream.run(assert(Compress.decoder("zlib")), packed:sub(1, -3))
  assert(out == nil and tostring(trouble):find("truncated", 1, true) ~= nil, trouble)
end

local function test_run_raises_on_a_negative_max_bytes()
  Test.raises(function() local _, _ = Stream.run(shouting(), "x", -1) end, "max_bytes")
end

--- Every line [`Stream.lines`] gives `reader`, through `read`, and why it
--- stopped.
local function all_lines(reader: Stream.Reader, max_bytes?: integer): {string}, string
  local lines = Stream.lines(reader, max_bytes)
  local got: mut {string} = {}
  while true do
    local line, trouble = lines:next()
    if line == nil then return got, tostring(trouble) end
    if line == false then return got, "" end
    got[#got + 1] = line
  end
end

--- A Reader handing out `s` a byte at a time, whatever it is asked for.
local function trickle(s: string, size?: integer): Stream.Reader
  local inner = Stream.from_string(s)
  local r: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max_bytes?: integer): (string | false) | (nil, Failure)
      return inner:read(size or 1)
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure)
      return inner:close()
    end,
  }
  return r
end

local function test_lines_split_on_newlines_whatever_the_chunks()
  local cases: {Split} = {
    { text = "a\nb\n", lines = { "a", "b" } },
    { text = "a\nb", lines = { "a", "b" } },
    { text = "", lines = {} },
    { text = "\n\n", lines = { "", "" } },
    { text = "a\r\n\r\nb\r\n", lines = { "a", "", "b" } },
    { text = "a\rb\r\r\nc\r", lines = { "a\rb\r", "c\r" } },
    { text = "one\n\nthree", lines = { "one", "", "three" } },
  }
  for _, case in ipairs(cases) do
    local want = table.concat(case.lines, "|")
    for _, reader in ipairs({ Stream.from_string(case.text), trickle(case.text) }) do
      local got, trouble = all_lines(reader)
      assert(trouble == "", trouble)
      assert(table.concat(got, "|") == want, string.format("%q: %s", case.text,
        table.concat(got, "|")))
    end
  end
end

--- A line may be as long as the limit, and no longer, ended by "\n" or
--- by the end of the stream; once it fails, it keeps failing.
local function test_lines_hold_a_line_to_the_limit()
  for _, reader in ipairs({ Stream.from_string("12345\n1234"), trickle("12345\n1234"),
      trickle("12345") }) do
    local got, trouble = all_lines(reader, 5)
    assert(trouble == "" and got[1] == "12345", trouble)
  end
  for _, text in ipairs({ "ok\n123456\nafter", "ok\n123456" }) do
    local lines = Stream.lines(trickle(text), 5)
    assert(Test.line(lines) == "ok")
    local line, why = lines:next()
    assert(line == nil and tostring(why):find("longer than 5 bytes", 1, true) ~= nil, why)
    local again, again_why = lines:next()
    assert(again == nil and tostring(again_why) == tostring(why))
  end
  for _, bad in ipairs({ 0, -1 }) do
    assert(not pcall(Stream.lines, Stream.from_string(""), bad)) -- checked: alternatives_as_value
  end
end

--- A line spread over many small chunks is joined once, not re-copied
--- per chunk: one 128 KiB line a byte at a time takes about as long as
--- eight 16 KiB lines do, where copying the partial line per byte would
--- take eight times as long or more. The bound is on that ratio of two runs
--- over the same bytes, alike in length, not on wall time, so it holds
--- on a slow core and on a loaded host.
local function test_a_long_line_in_small_chunks_costs_linear_time()
  local short = string.rep("x", 1 << 14)
  local long = string.rep(short, 8)
  local shorts = string.rep(short .. "\n", 8)
  -- The time to read `text` a byte at a time, checking its lines.
  local function timed(text: string, want: {string}): integer
    local started = Clock.monotonic_ns()
    local got, trouble = all_lines(trickle(text))
    local elapsed = Clock.monotonic_ns() - started
    assert(trouble == "" and #got == #want, trouble)
    for i, line in ipairs(want) do
      assert(got[i] == line)
    end
    return elapsed
  end
  local eight: mut {string} = {}
  for i = 1, 8 do
    eight[i] = short
  end
  -- The least of three of each, taken in turn, so a pause elsewhere on
  -- the host inflates neither.
  local one_ns, eight_ns = math.maxinteger, math.maxinteger
  for _ = 1, 3 do
    one_ns = math.min(one_ns, timed(long .. "\n", { long }))
    eight_ns = math.min(eight_ns, timed(shorts, eight))
  end
  local ratio = one_ns / math.max(eight_ns, 1)
  -- About 1 here, on the checked core too; copying per byte gives 13 to 17.
  assert(ratio < 3, string.format("one line took %d ms, eight %d ms: %.1fx",
    one_ns // 1000000, eight_ns // 1000000, ratio))
end

--- A Reader's failure ends the lines with it, after the ones before.
local function test_lines_stop_at_a_reader_failure()
  local boom = Failure.new("boom", "disk")
  local inner = Stream.from_string("a\nb")
  local r: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
      local chunk, trouble = inner:read(max_bytes)
      if chunk == nil then return nil, trouble end
      if chunk == false then return nil, boom end
      return chunk
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  local lines = Stream.lines(r)
  local seen: mut {string} = {}
  for line in lines:each() do
    seen[#seen + 1] = line
  end
  assert(#seen == 1 and seen[1] == "a", table.concat(seen, "|"))
  -- The Reader's own failure, its path kept, and from `rest` too.
  assert(lines:failure() == boom, lines:failure())
  local _, trouble = lines:rest():read()
  assert(trouble == boom, trouble)
end

--- A Reader whose read returns its chunks in turn, an empty one as a
--- read that ends with `why`.
local class Paused is Stream.Reader
  chunks: {string}
  why: string
  mut at: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    self.at = self.at + 1
    local chunk = self.chunks[self.at]
    if chunk == nil then return false end
    if chunk == "" then return nil, Failure.of_words(self.why) end
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    self.at = #self.chunks
    return true
  end
end

--- A read the Reader ends with a timeout or a cancel leaves the lines usable, the part of a line read so far
--- kept: a caller may read again.
local function test_lines_survive_a_timeout_or_a_cancel()
  for _, why in ipairs({ Poll.TIMEOUT, Poll.CANCELLED }) do
    local r: Paused = { chunks = { "par", "", "tial\nnext\n" }, why = why, at = 0, skip = nil }
    local lines = Stream.lines(r)
    local line, trouble = lines:next()
    assert(line == nil and tostring(trouble) == why, trouble)
    assert(lines:failure() == trouble, "a loop that stops here is not taken for the end")
    assert(Test.line(lines) == "partial")
    assert(lines:failure() == nil, lines:failure())
    assert(Test.line(lines) == "next")
    local last, _ = lines:next()
    assert(last == false)
  end
end

local function test_each_reads_every_line_and_leaves_no_failure()
  local lines = Stream.lines(Stream.from_string("x\ny\n"))
  local seen: mut {string} = {}
  for line in lines:each() do
    seen[#seen + 1] = line
  end
  assert(table.concat(seen, "|") == "x|y" and lines:failure() == nil)
end

--- `each` gives the lines `read` gives, whatever the chunks: a line one chunk ends, one spread over chunks, one past
--- the limit (which ends the lines with why), and an empty one; and lines from `each`, `read` and `rest` taken in turn
--- are the text in order.
local function test_each_gives_the_lines_read_gives()
  local text = "one\n\n" .. string.rep("x", 9) .. "\nfour\r\n\r\n123456\nafter"
  local function in_threes(s: string): Stream.Reader return trickle(s, 3) end
  for _, make in ipairs({ Stream.from_string, trickle, in_threes }) do
    local by_read: mut {string} = {}
    local reading = Stream.lines(make(text), 9)
    while true do
      local line, why = reading:next()
      assert(line ~= nil, tostring(why))
      if line == false then break end
      by_read[#by_read + 1] = line
    end
    local by_each: mut {string} = {}
    local each = Stream.lines(make(text), 9)
    for line in each:each() do
      by_each[#by_each + 1] = line
    end
    assert(table.concat(by_each, "|") == table.concat(by_read, "|"), table.concat(by_each, "|"))
    assert(table.concat(by_each, "|") == "one||xxxxxxxxx|four||123456|after", table.concat(by_each, "|"))
    local long = Stream.lines(make("ab\n" .. string.rep("y", 6) .. "\nz\n"), 5)
    local got: mut {string} = {}
    for line in long:each() do
      got[#got + 1] = line
    end
    assert(table.concat(got, "|") == "ab", table.concat(got, "|"))
    assert(tostring(long:failure()):find("longer than 5 bytes", 1, true) ~= nil, long:failure())
    local mixed = Stream.lines(make("a\nb\nc\nd\ne\n"))
    local next_line = mixed:each()
    assert(next_line() == "a" and Test.line(mixed) == "b" and next_line() == "c")
    local after, _ = Stream.read_all(mixed:rest())
    assert(after == "d\ne\n", after)
  end
end

--- `rest` gives exactly the bytes after the last line read: those the
--- lines read ahead, then the Reader's own, however the Reader chunks
--- them, a partial last line and none at all among them.
local function test_rest_gives_the_bytes_after_the_last_line()
  local long = string.rep("x", 200000)
  local cases: {Rest} = {
    { text = "a\nb\nbody", count = 1, want = "b\nbody" },
    { text = "a\nb\nbody", count = 2, want = "body" },
    { text = "a\nb\n", count = 2, want = "" },
    { text = "a\nb", count = 1, want = "b" },
    { text = "a\n", count = 0, want = "a\n" },
    { text = "", count = 0, want = "" },
    { text = "head\r\n\r\n" .. long, count = 2, want = long },
  }
  for _, case in ipairs(cases) do
    local text, count, want = case.text, case.count, case.want
    for _, reader in ipairs({ Stream.from_string(text), trickle(text) }) do
      local lines = Stream.lines(reader)
      for _ = 1, count do
        local _ = Test.line(lines)
      end
      local rest = lines:rest()
      local got = assert(Stream.read_all(rest))
      assert(got == want, string.format("%q after %d: %q", text:sub(1, 20), count,
        got:sub(1, 20)))
      local after, trouble = rest:read()
      assert(after == false, trouble)
    end
  end
end

--- Once the lines have met the end, `rest` has nothing, and reads the
--- Reader no more.
local function test_rest_after_the_last_line_reads_nothing_more()
  local inner = Stream.from_string("a\nb")
  local ended: boolean = false
  local r: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
      assert(not ended, "read past the end")
      local chunk, trouble = inner:read(max_bytes)
      if chunk == nil then return nil, trouble end
      if chunk == false then ended = true end
      return chunk
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  local lines = Stream.lines(r)
  local seen: mut {string} = {}
  for line in lines:each() do
    seen[#seen + 1] = line
  end
  assert(table.concat(seen, "|") == "a|b")
  local chunk, trouble = lines:rest():read()
  assert(chunk == false, trouble)
end

--- A failure stays: every read of `rest` of failed lines returns it,
--- and gives none of the bytes past it.
local function test_rest_after_a_failure_answers_the_failure()
  local lines = Stream.lines(trickle("ok\n123456\nafter"), 5)
  assert(Test.line(lines) == "ok")
  local _, why = lines:next()
  assert(tostring(why):find("longer than 5 bytes", 1, true) ~= nil, why)
  local rest = lines:rest()
  for _ = 1, 2 do
    local chunk, trouble = rest:read()
    assert(chunk == nil and trouble == why, trouble)
  end
end

--- A Reader that raises in the middle of a line leaves that line's
--- start with the lines, and `rest` gives it back before the rest.
local function test_rest_after_a_raise_keeps_the_start_of_a_line()
  local answers: {string | boolean} = { "a\npar", false, "tial\nbody" }
  local next_answer: integer = 0
  local r: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max_bytes?: integer): (string | false) | (nil, Failure)
      next_answer = next_answer + 1
      local answer = answers[next_answer]
      if answer == false then error("raised") end
      if answer == nil then return false end
      return answer as string -- checked: cast_refused
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  local lines = Stream.lines(r)
  assert(Test.line(lines) == "a")
  Test.raises(function() local _, _ = lines:next() end)
  local got = assert(Stream.read_all(lines:rest()))
  assert(got == "partial\nbody", got)
end

--- `rest` ends the lines: a later `read`, `each` or `rest` raises
--- rather than take bytes the Reader gave away; closing the Reader it
--- gave closes the lines' Reader, once.
local function test_rest_ends_the_lines_and_closes_the_reader()
  local closes: integer = 0
  local inner = Stream.from_string("a\nb\n")
  local r: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
      return inner:read(max_bytes)
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure)
      closes = closes + 1
      return true
    end,
  }
  local lines = Stream.lines(r)
  assert(Test.line(lines) == "a")
  local rest = lines:rest()
  for _, call in ipairs({
      function() local _, _ = lines:next() end,
      function() lines:rest() end,
      function()
        for _ in lines:each() do
        end
      end,
  }) do
    local ok, trouble = pcall(call as function(): any) -- checked: cast_refused
    assert(not ok and tostring(trouble):find("ended at `rest`", 1, true) ~= nil,
      tostring(trouble))
  end
  assert(assert(Stream.read_all(rest)) == "b\n")
  assert(rest:close())
  assert(rest:close())
  assert(closes == 1, tostring(closes))
end

--- A Writer whose writes fail from the `fails_at`th on, counting its
--- aborts and closes.
local class Failing is Stream.Writer
  mut aborts: integer
  mut closes: integer
  mut writes: integer
  fails_at: integer

  function write(self, _data: string): (true) | (nil, Failure)
    self.writes = self.writes + 1
    if self.writes >= self.fails_at then return nil, Failure.of_words("disk full") end
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.closes = self.closes + 1
    return true
  end

  function abort(self): (true) | (nil, Failure)
    self.aborts = self.aborts + 1
    return true
  end
end

local function failing(fails_at: integer): Failing
  local f: Failing = { aborts = 0, closes = 0, writes = 0, fails_at = fails_at }
  return f
end

--- A Reader that gives `chunks` one `read` at a time, whatever `max_bytes`
--- asks, then fails with `failure` (an end of file when it is ""), a
--- Failure given as it is.
local function chunked(chunks: {string}, failure: string | Failure): Stream.Reader
  local at: integer = 0
  local r: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max_bytes?: integer): (string | false) | (nil, Failure)
      at = at + 1
      local chunk = chunks[at]
      if chunk ~= nil then return chunk end
      if failure == "" then return false end
      if failure is string then return nil, Failure.new(failure) end
      return nil, failure
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  return r
end

local function test_read_up_to_gathers_pieces_up_to_the_count()
  local got, why = Stream.read_up_to(chunked({ "ab", "c", "def" }, ""), 6)
  assert(got == "abcdef" and why == nil, tostring(got))
  got, why = Stream.read_up_to(Stream.from_string("abcdef"), 4)
  assert(got == "abcd" and why == nil)
  assert(assert(Stream.read_up_to(Stream.from_string("abc"), 0)) == "")
end

local function test_read_up_to_tells_a_clean_end_from_a_truncation()
  local got, why = Stream.read_up_to(Stream.from_string(""), 4)
  assert(got == "" and why == nil, tostring(got))
  got, why = Stream.read_up_to(chunked({ "ab", "c" }, ""), 4)
  assert(got == "abc" and why == nil, tostring(got))
end

local function test_read_up_to_answers_a_failure_and_drops_what_was_read()
  local got, why = Stream.read_up_to(chunked({ "ab" }, "disk on fire"), 4)
  assert(got == nil and tostring(why) == "disk on fire", tostring(why))
  got, why = Stream.read_up_to(chunked({}, "disk on fire"), 4)
  assert(got == nil and tostring(why) == "disk on fire", tostring(why))
end

local function test_read_at_most_fails_as_the_reader_does()
  local got, why = Stream.read_at_most(chunked({ "ab" }, "disk on fire"), 4)
  assert(got == nil and tostring(why):find("disk on fire", 1, true) ~= nil, tostring(why))
end

local function test_reading_helpers_keep_the_readers_failure_as_it_is()
  local timeout = Failure.timeout(Poll.TIMEOUT, "/dev/tty")
  local reads: {string: function(Stream.Reader): (string) | (nil, Failure)} = {
    read_up_to = function(r: Stream.Reader): (string) | (nil, Failure)
      return Stream.read_up_to(r, 4)
    end,
    read_exact = function(r: Stream.Reader): (string) | (nil, Failure)
      return Stream.read_exact(r, 4)
    end,
    read_all = Stream.read_all,
  }
  local before: {{string}} = { {}, { "ab" } }
  for name, read in pairs(reads) do
    for _, chunks in ipairs(before) do
      local got, why = read(chunked(chunks, timeout))
      assert(got == nil and why == timeout, name .. ": " .. tostring(why and why.kind))
    end
    local got, why = read(chunked({}, Failure.cancelled()))
    assert(got == nil and why.kind == "cancelled", name)
  end
end

local function test_open_and_create_keep_the_errno_and_the_path(tmp: string)
  local missing = tmp .. "/missing"
  local r, trouble = Stream.open(missing)
  assert(r == nil and trouble.kind == "system" and trouble.errno == sys.ENOENT and trouble.path == missing,
    tostring(trouble))
  local target = tmp .. "/missing/target"
  local w, why = Stream.create(target)
  assert(w == nil and why.kind == "system" and why.errno == sys.ENOENT and why.path == target, tostring(why))
end

--- A Reader whose first read times out; then it gives "cd" and ends.
local class Stalling is Stream.Reader
  mut reads: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    self.reads = self.reads + 1
    if self.reads == 1 then return nil, Failure.timeout(Poll.TIMEOUT, "/dev/tty") end
    if self.reads == 2 then return "cd" end
    return false
  end

  function close(self): (true) | (nil, Failure) return true end
end

--- A transform gives its source's Failure as it is: a timeout leaves it
--- readable, and any other failure ends it.
local function test_transform_keeps_the_sources_failure_as_it_is()
  local same: Fake = {
    pending = function(_self: Fake): boolean return false end,
    update = function(_self: Fake, chunk: string, _max_bytes?: integer): (string) | (nil, Failure)
      return chunk
    end,
    finish = function(_self: Fake): (string) | (nil, Failure) return "" end,
  }
  local source: Stalling = { reads = 0, skip = nil }
  local r = Stream.transform(source, same)
  local got, why = r:read()
  assert(got == nil and why.kind == "timeout" and why.path == "/dev/tty", tostring(why))
  assert(assert(Stream.read_all(r)) == "cd")
  local disk = Failure.new("disk on fire")
  local ended = Stream.transform(chunked({ "ab" }, disk), same)
  local ab, _ = ended:read()
  assert(ab == "ab")
  local _, first = ended:read()
  local _, again = ended:read()
  assert(first == disk and again == disk, tostring(first))
end

local function test_copy_n_copies_exactly_n_bytes_and_no_more()
  local r = Stream.from_string(string.rep("x", 200000) .. "tail")
  local c = Stream.collect()
  local ok, why = Stream.copy_n(r, c, 200000)
  assert(ok and why == nil, why)
  assert(c:result() == string.rep("x", 200000))
  assert(drain(r) == "tail", "copy_n read past its count")
  ok, why = Stream.copy_n(r, c, 0)
  assert(ok and why == nil)
end

local function test_copy_n_fails_on_a_short_reader_and_on_either_side_failing()
  local c = Stream.collect()
  local ok, why = Stream.copy_n(Stream.from_string("abc"), c, 10)
  assert(not ok and tostring(why):find("stated size", 1, true) ~= nil and tostring(why):find("wanted 10 bytes, got 3", 1, true) ~= nil, why)
  assert(c:result() == "abc")
  ok, why = Stream.copy_n(chunked({ "ab" }, "disk on fire"), Stream.collect(), 10)
  assert(not ok and tostring(why) == "disk on fire", why)
  ok, why = Stream.copy_n(Stream.from_string("abc"), failing(1), 3)
  assert(not ok and tostring(why) == "disk full", why)
end

local function test_sticky_keeps_the_first_failure_and_aborts_once()
  local w = failing(2)
  local sink = Stream.sticky(w, "fmt")
  assert(sink:put("a"))
  local ok, trouble = sink:put("b")
  assert(not ok and tostring(trouble) == "disk full", tostring(trouble))
  ok, trouble = sink:put("c")
  assert(not ok and tostring(trouble) == "disk full", tostring(trouble))
  ok, trouble = sink:close("trailer")
  assert(not ok and tostring(trouble) == "disk full", tostring(trouble))
  assert(w.aborts == 1 and w.closes == 0)
end

local function test_sticky_names_its_own_failures()
  local sink = Stream.sticky(failing(99), "fmt")
  local ok, trouble = sink:fail("")
  assert(not ok and tostring(trouble) == "fmt: write failed", tostring(trouble))
  sink = Stream.sticky(failing(99), "fmt")
  assert(sink:close(""))
  ok, trouble = sink:usable()
  assert(not ok and tostring(trouble) == "fmt: the writer is closed", tostring(trouble))
end

local function test_sticky_closes_once_with_its_trailer()
  local c = Stream.collect()
  local sink = Stream.sticky(c, "fmt")
  assert(sink:put("body."))
  assert(sink:close("end"))
  assert(sink:close("again"))
  assert(sink:abort())
  assert(c:result() == "body.end", c:result())
end

--- Benches. 1 MiB of text in 16384 lines.
local function lines_mib(): string
  local parts: mut {string} = {}
  for i = 1, 16384 do
    parts[i] = string.rep("x", 60 + i % 7)
  end
  return table.concat(parts, "\n") .. "\n"
end

local function bench_lines_1_mib(b: Bench.B)
  local text = lines_mib()
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local count = 0
    for _ in Stream.lines(Stream.from_string(text)):each() do
      count = count + 1
    end
    assert(count == 16384)
  end
end

local function bench_read_all_1_mib(b: Bench.B)
  local text = lines_mib()
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(#assert(Stream.read_all(Stream.from_string(text))) == #text)
  end
end

--- Bench: 1 MiB of random bytes read in chunks of 4 KiB.
local function bench_from_string_chunks_1_mib(b: Bench.B)
  local bytes = Rand.new(2026):bytes(1024 * 1024)
  b.bytes = #bytes
  b.reset()
  for _ = 1, b.n do
    local r = Stream.from_string(bytes, 4096)
    while true do
      local chunk, why = r:read(4096)
      if chunk == nil then error(tostring(why)) end
      if chunk == false then break end
    end
  end
end

local function test_a_prepended_reader_takes_any_max_bytes_within_its_prefix()
  local reader = Stream.prepend("abc", Stream.from_string("de"))
  assert(reader:read(1)! == "a" and reader:read(math.maxinteger)! == "bc" and reader:read(math.maxinteger)! == "de")
end

local function bench_read_all_1_mib_string(b: Bench.B)
  local text = ("x"):rep(1 << 20)
  b.reset()
  for _ = 1, b.n do
    local _ = Stream.read_all(Stream.from_string(text))!
  end
end

local function bench_read_all_small_file(b: Bench.B)
  local path = b.dir .. "/small"
  Fs.write(path, ("some words\n"):rep(1000))!
  b.reset()
  for _ = 1, b.n do
    local _ = Stream.read_all(Stream.open(path)!)!
  end
end
