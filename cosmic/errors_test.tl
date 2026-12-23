--- [`Errors.guidance_in`] over a catalog of the test's own: which row an
--- uncaught error's message is matched to, and what is printed for it.
--- [`Errors.guidance`] asks each database the store holds the same way
--- (cosmic/errors_example.tl shows it over the binary's own catalog).
local Errors = require("cosmic.errors")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local source_run = require("internal.cosmic.source_run")

-- The place of an error is read from this module's own source.
Test.policy{ store_text = true }

--- A catalog row: its message, its own guidance (nil to take the doc
--- comment of `symbol` in `module` instead), and where it was found.
local record Row
  message: string
  text: string?
  module: string
  symbol: string
  file: string
  line: integer
end

--- A database holding `rows` in its catalog, indexed as a projection's
--- is, and `docs` as doc comments by symbol.
local function catalog(rows: {Row}, docs?: {string:string}): Sqlite.Handle
  local db = assert(Sqlite.memory())
  assert(db:exec([[
    CREATE TABLE catalog (id INTEGER PRIMARY KEY, kind TEXT NOT NULL,
      module TEXT NOT NULL, symbol TEXT, message TEXT, text TEXT,
      file TEXT NOT NULL, line INTEGER NOT NULL);
    CREATE TABLE docs (id INTEGER PRIMARY KEY, module TEXT NOT NULL,
      source_symbol TEXT NOT NULL, text TEXT NOT NULL);
    CREATE VIRTUAL TABLE catalog_fts USING fts5(message, text,
      content=catalog, content_rowid=id);
  ]]))
  for _, row in ipairs(rows) do
    local text: Sqlite.Value = {}
    local row_text = row.text
    if row_text ~= nil then
      text = { text = row_text }
    end
    assert(db:run("INSERT INTO catalog (kind, module, symbol, message, " ..
        "text, file, line) VALUES ('extracted', ?1, ?2, ?3, ?4, ?5, ?6)",
      { { text = row.module }, { text = row.symbol }, { text = row.message }, text,
        { text = row.file }, { integer = row.line } }))
  end
  for symbol, doc in pairs(docs or {}) do
    assert(db:run("INSERT INTO docs (module, source_symbol, text) " ..
        "VALUES ('zorb', ?1, ?2)", { { text = symbol }, { text = doc } }))
  end
  assert(db:exec("INSERT INTO catalog_fts(catalog_fts) VALUES ('rebuild')"))
  return db
end

local function row(message: string, text?: string, line?: integer): Row
  return { message = message, text = text, module = "zorb",
    symbol = "Zorb.frob", file = "zorb.tl", line = line or 12 }
end

local function test_a_message_holding_a_rows_text_gets_its_guidance()
  local db = catalog({ row("the quuxifier refused the zorblax",
    "Frobs a zorblax.\nA second line.\n@param x ignored\nA third.") })
  local text = Errors.guidance_in(db, "frob: the quuxifier refused the zorblax at 3")
  assert(text == "cosmic: Zorb.frob (zorb.tl:12): Frobs a zorblax.\n" ..
      "cosmic:   A second line.\ncosmic:   A third.\n", tostring(text))
end

--- A row is matched by its own text, not by the words the two share, and
--- text of one significant word says too little: "not" and "the" alone
--- relate nothing.
local function test_shared_words_are_not_enough()
  local db = catalog({ row("the quuxifier is not ready", "Guidance.") })
  local matched = Errors.guidance_in(db, "frob: the quuxifier is not ready yet")
  assert(matched ~= nil and matched:find("Guidance.", 1, true) ~= nil, tostring(matched))
  assert(Errors.guidance_in(db, "the quuxifier is ready") == nil)
  assert(Errors.guidance_in(db, "ready: the quuxifier") == nil)
  assert(Errors.guidance_in(db, "The quuxifier is not ready") == nil, "the text is told apart by case")
  assert(Errors.guidance_in(catalog({ row("the quuxifier is not", "One.") }), "the quuxifier is not") == nil,
    "one significant word says too little")
  local three = catalog({ row("zorblax quuxifier gleeble", "Three.") })
  assert(Errors.guidance_in(three, "zorblax quuxifier flarb") == nil, "two words of three")
end

--- A dynamic part of a row's message is a byte 1: every literal piece must be in the message, whole and in order. A
--- path's words and a number are no part of a row's text.
local function test_each_piece_of_a_rows_text_must_be_held_in_order()
  local db = catalog({ row("bad zorblax \1s found in \1", "Pieces.") })
  local text = Errors.guidance_in(db, "quux: bad zorblax 3s found in /tmp/x.toml")
  assert(text ~= nil and text:find("Pieces.", 1, true) ~= nil, tostring(text))
  assert(Errors.guidance_in(db, "s found in bad zorblax 3") == nil, "out of order")
  assert(Errors.guidance_in(db, "bad zorblax found in x") == nil, "a piece not whole")
  local read = catalog({ row("its quuxes cannot be read: \1", "Quuxes.") })
  local errno = Errors.guidance_in(read, "cannot read x.toml: No such file or directory")
  assert(errno == nil, tostring(errno))
end

--- Of the rows whose text a message holds, the one with the most of it is taken.
local function test_the_row_with_the_most_text_is_taken()
  local function held(message: string, text: string): Row
    return { message = message, text = text, module = "zorb", symbol = "Zorb." .. text:sub(1, -2), file = "zorb.tl",
      line = 3 }
  end
  -- The index ranks the short row of rare words first, and the long one holds more of the message.
  local rows: mut {Row} = { held("zorblax flarb \1", "Stray."),
    held("the quuxifier at the gleeble of the \1", "Fitting.") }
  for i = 1, 8 do
    rows[#rows + 1] = held("quuxifier gleeble filler " .. tostring(i), "Filler" .. tostring(i) .. ".")
  end
  local text = Errors.guidance_in(catalog(rows), "zorblax flarb the quuxifier at the gleeble of the 4")
  assert(text ~= nil and text:find("Fitting.", 1, true) ~= nil, tostring(text))
end

--- What says nothing of which failure it is matches no row: a limit, a type, and the words of an errno. A long path
--- leaves room in the query for the words after it.
local function test_words_of_anyones_message_match_no_row()
  local db = catalog({ row("\1more than \1", "Limit."), row("\1: Permission denied", "Errno.") })
  assert(Errors.guidance_in(db, "zorb: holds more than 65536 fields") == nil)
  assert(Errors.guidance_in(db, "/srv/more than one/x.toml: No such file or directory") == nil)
  assert(Errors.guidance_in(db, "x: Permission denied") == nil)
  local own = catalog({ row("\1 build directory \1", "Own.") })
  local kept = Errors.guidance_in(own, "no build directory /x: No such file or directory")
  assert(kept ~= nil and kept:find("Own.", 1, true) ~= nil, "a row's words ahead of the errno count: " .. tostring(kept))
  assert(Errors.guidance_in(catalog({ row("\1 must be a string", "Type.") }), "body must be a string") == nil)
  local path = "/a1/bb/cc/dd/ee/ff/gg/hh/ii/jj/kk/ll/mm/nn/oo/pp/x.db: "
  local found = Errors.guidance_in(catalog({ row("zorblax: expected a quuxifier", "Parse.") }),
    path .. "zorblax: expected a quuxifier")
  assert(found ~= nil and found:find("Parse.", 1, true) ~= nil, "a path takes none of the words: " .. tostring(found))
end

--- A row that shares only the words of a comparison with a message is no match, and those words still tell one row from
--- another where a word beside them is shared too.
local function test_the_words_of_a_comparison_are_not_enough()
  local db = catalog({ row("\1 zorblax gleeble: want \1, got \1", "One."), row("zorb: truncated: skipping \1", "Skipping.", 13),
    row("zorb: truncated: wanted \1, got \1", "Truncated.", 14) })
  assert(Errors.guidance_in(db, "x: want 1, got 2") == nil)
  assert(Errors.guidance_in(catalog({ row("\1: want \1, got \1", "Bare.") }), "x: want 1, got 2") == nil)
  local one = Errors.guidance_in(db, "quuxifier zorblax gleeble: want 1, got 2")
  assert(one ~= nil and one:find("One.", 1, true) ~= nil, tostring(one))
  local truncated = Errors.guidance_in(db, "zorb: truncated: wanted 8, got 3")
  assert(truncated ~= nil and truncated:find("Truncated.", 1, true) ~= nil, tostring(truncated))
end

--- Where functions word a failure alike, punctuation aside, each is named, one with two such rows once,
--- and past three their number is told.
local function test_functions_that_share_a_message_are_each_named()
  local function from(module: string, symbol: string, line: integer, words?: string): Row
    return { message = words or "the zorblax is zero", text = nil, module = module, symbol = symbol,
      file = module .. ".tl", line = line }
  end
  local message = "zorb: the zorblax is zero"
  local prove, verify = from("zorb", "Zorb.prove", 48), from("zorb", "Zorb.verify", 53, ": The zorblax is zero, ")
  local other = from("zorb", "Zorb.other", 70, "the zorblax is not zero")
  local said = Errors.guidance_in(catalog({ prove, verify, from("zorb", "Zorb.prove", 60), other }), message)
  assert(said == "cosmic: from Zorb.prove (zorb.tl:48) or Zorb.verify (zorb.tl:53)\n", tostring(said))
  local many = Errors.guidance_in(catalog({ prove, verify, from("quux", "Quux.a", 1), from("quux", "Quux.b", 2),
    from("quux", "Quux.c", 3) }), message)
  assert(many == "cosmic: from Zorb.prove (zorb.tl:48) or Zorb.verify (zorb.tl:53) or Quux.a (quux.tl:1) or 2 more\n",
    tostring(many))
end

--- In a program run from its source, only the functions of the modules the program carries are named.
local function test_functions_the_program_does_not_carry_are_not_named()
  local function from(module: string, symbol: string): Row
    return { message = "the zorblax is zero", text = nil, module = module, symbol = symbol, file = module .. ".tl",
      line = 1 }
  end
  local db = catalog({ from("lib", "Lib.a"), from("other", "Other.a"), from("cmd.spam.near", "Near.a") })
  assert(db:exec([[
    CREATE TABLE modules (path TEXT, kind TEXT, file TEXT);
    INSERT INTO modules VALUES ('cmd.spam.main', 'module', 'cmd/spam/main.tl'), ('lib', 'module', 'lib.tl'),
      ('other', 'module', 'other.tl'), ('cmd.spam.near', 'module', 'cmd/spam/near.tl');
    CREATE TABLE imports (path TEXT, requires TEXT);
    INSERT INTO imports VALUES ('cmd.spam.main', 'lib');
  ]]))
  local before = source_run.main
  source_run.main = "cmd.spam.main"
  local said = Errors.guidance_in(db, "zorb: the zorblax is zero")
  source_run.main = before
  assert(said == "cosmic: from Lib.a (lib.tl:1) or Near.a (cmd.spam.near.tl:1)\n", tostring(said))
end

--- A row with no guidance of its own prints one line naming its
--- function and `cosmic docs`, not the function's whole doc comment, and
--- a row with no line names its file. A row with text of its own, as
--- above, still prints all of it.
local function test_a_row_without_text_names_its_function_in_one_line()
  local doc = "Frobs the zorblax.\nA second line.\n@param x ignored\nA third."
  local db = catalog({ row("quuxifier zorblax", nil, 0),
    row("flarb gleeble", nil, 7) }, { ["Zorb.frob"] = doc })
  assert(Errors.guidance_in(db, "quuxifier zorblax") ==
      "cosmic: from Zorb.frob (zorb.tl); cosmic docs Zorb.frob\n")
  assert(Errors.guidance_in(db, "flarb gleeble") ==
      "cosmic: from Zorb.frob (zorb.tl:7); cosmic docs Zorb.frob\n")
end

--- A message with only function words asks nothing.
local function test_a_message_of_function_words_asks_nothing()
  local db = catalog({ row("the and of", "Guidance.") })
  assert(Errors.guidance_in(db, "the and of") == nil)
  assert(Errors.guidance_in(db, "") == nil)
end

--- A database with no catalog, as a project's may be, has no guidance
--- for any message: [`Errors.guidance`] goes on to the next.
local function test_a_database_without_a_catalog_has_none()
  local db = assert(Sqlite.memory())
  assert(Errors.guidance_in(db, "the quuxifier refused the zorblax") == nil)
end

--- A coroutine that raised is traced from where it raised, not from
--- the resume that reported it.
local function test_trace_of_names_where_a_coroutine_raised()
  local function inner()
    error("boom")
  end
  local worker = coroutine.create(function() inner() end)
  local ok, err = coroutine.resume(worker)
  assert(not ok)
  local text = Errors.trace_of(worker, tostring(err))
  assert(text:find("boom", 1, true) ~= nil, text)
  assert(text:find("inner", 1, true) ~= nil, text)
  assert(Errors.trace_of(worker):find("stack traceback:", 1, true) == 1)
  assert(Errors.trace_of(worker, "it raised"):find("it raised\nstack traceback:", 1, true) == 1)
end

--- For the running coroutine the first frame is the caller's, as
--- `trace`'s is.
local function test_trace_of_the_running_coroutine_starts_at_its_caller()
  local function caller_frame(): string
    local text = Errors.trace_of((coroutine.running()))
    return text
  end
  local frames = caller_frame()
  local first = frames:match("stack traceback:\n\t([^\n]*)")
  assert(first ~= nil and first:find("caller_frame", 1, true) ~= nil, tostring(first))
  assert(first:find("errors.tl", 1, true) == nil, first)
end

--- The default level 1 is the caller: the first frame is the line that
--- called `trace`, not `trace` itself; each level after skips one more.
local function test_trace_starts_at_its_caller()
  local function here(level?: integer): string
    local text = Errors.trace(nil, level)
    return text
  end
  local first, second = here():match("stack traceback:\n\t([^\n]*)\n\t([^\n]*)")
  assert(first ~= nil and first:find("'here'", 1, true) ~= nil, tostring(first))
  assert(first:find("errors.tl", 1, true) == nil, first)
  assert(second ~= nil and second:find("test_trace_starts_at_its_caller", 1, true) ~= nil,
    tostring(second))
  local skipped = here(2):match("stack traceback:\n\t([^\n]*)")
  assert(skipped ~= nil and skipped:find("'here'", 1, true) == nil, tostring(skipped))
  assert(Errors.trace("where it went wrong"):find("where it went wrong\nstack traceback:", 1, true) == 1)
end

--- A message Lua wrote shares ordinary words with a row about something
--- else; the catalog is for cosmic's own messages, so it earns no guidance.
local function test_a_message_lua_wrote_gets_no_guidance()
  local db = catalog({
    row("the record has a nil value in its field", "Reads the next record."),
    row("no module found in the store", "Finds a module."),
    row("table expected, got nil for the string", "Takes a policy."),
  })
  local own = {
    "attempt to concatenate a nil value (field 'path')",
    "t.tl:7: attempt to concatenate a nil value (field 'path')\nstack traceback:\n\t[C]: in ?",
    "module 'x' not found:\n\tno field package.preload['x']\n\tno module 'x' in the store",
    "bad argument #1 to 'insert' (table expected, got nil for the string)",
    "[string \"a b\"]:1: attempt to concatenate a nil value (field 'path')",
    "[string \"a b...\"]:2: bad argument #2 to 'open' (table expected, got nil for the string)",
    "t.tl:3: bad argument #2 to 'open' (table expected, got nil for the string)",
  }
  for _, message in ipairs(own) do
    assert(Errors.guidance_in(db, message) == nil, message)
  end
  -- The same words in a message cosmic wrote, or one that only quotes
  -- Lua's, still match.
  assert(Errors.guidance_in(db, "the record has a nil value in its field") ~= nil)
  assert(Errors.guidance_in(db, "wrapped: t.tl:7: attempt to concatenate a nil value: " ..
      "the record has a nil value in its field") ~= nil)
end

--- A level below 1 would name the wrapper or the binding, so it raises;
--- one past the stack leaves just the heading.
local function test_trace_refuses_a_level_below_one()
  Test.raises(function() Errors.trace(nil, 0) end, "level must be at least 1")
  Test.raises(function() Errors.trace(nil, -1) end)
  assert(Errors.trace(nil, 1000) == "stack traceback:")
end

--- The words of an errno a message ends with are no row's text by themselves.
local function test_a_row_is_matched_by_more_than_an_errno()
  local db = catalog({ row("no such project directory"), row("the vault could not be opened: Permission denied") })
  assert(Errors.guidance_in(db, "/me/project/a.txt: No such file or directory") == nil)
  assert(Errors.guidance_in(db, "/me/a.txt: Permission denied") == nil)
  assert(Errors.guidance_in(db, "t.tl:3: the vault could not be opened: Permission denied") ==
      "cosmic: from Zorb.frob (zorb.tl:12); cosmic docs Zorb.frob\n")
end

--- Where an error was raised is told from the message where it names a module the store holds, from where it was raised
--- otherwise, and not twice.
local function test_the_place_of_an_error_is_told_once()
  local here = assert(Store.module_source("cosmic.errors_test"))
  assert(here.file == "cosmic/errors_test.tl", here.file)
  local said = Errors.position("cosmic.errors_test:4: boom")
  assert(said ~= nil and said:find("cosmic: at cosmic/errors_test.tl:4: ", 1, true) == 1, tostring(said))
  assert(Errors.position("cosmic.errors_test:4: boom", "main:9") == "cosmic: at main:9\n", "the program's line")
  assert(Errors.position("main:2: boom", "main:9") == nil, "the message's line of the chunk")
  assert(Errors.position("/nope: No such file", "cosmic.errors_test:4") == said, "the place it was raised")
  assert(Errors.position("port:80: refused", "chunk:3") == "cosmic: at chunk:3\n", "a word and a number are no place")
  assert(Errors.position("chunk:3: boom", "chunk:3") == nil, "the message says it")
  assert(Errors.position("boom") == nil)
  assert(Errors.position("cosmic.errors_test:99999: boom", "cosmic.errors_test:99999") == nil, "no such line")
  -- Lua cuts the front of a long name in a message.
  local long = "/a/very/long/" .. ("d"):rep(50) .. "/z:4:q.tl"
  assert(Errors.position("..." .. long:sub(-56) .. ":3: boom", long .. ":9") == "cosmic: at " .. long .. ":3\n",
    "the line of the cut name")
  assert(Errors.position("..." .. ("x"):rep(56) .. ":8: boom", "main:9") == nil, "the cut name of another chunk")
  assert(Errors.position("... and 3 more", "main:9") == "cosmic: at main:9\n", "three dots alone are no cut name")
  assert(Errors.position("... at 10:30: late", "main:9") == "cosmic: at main:9\n", "a time is no line of a cut name")
end
