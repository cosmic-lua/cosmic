--- `ledger`: sums a CSV file of transactions by month.
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local ledger = require("ledger")

--- Prints the report of the file the words name.
local function report(got: Flags.Parsed): integer
  local io = Flags.std_io()
  local function complain(why: string): integer
    io.err("ledger: " .. why)
    return Flags.FAILED
  end
  local text, unread = Fs.read(got.words[1] or "")
  if text == nil then return complain(tostring(unread)) end
  local parsed, trouble = ledger.parse(text)
  if parsed == nil then return complain(trouble) end
  local made, why = ledger.summarize(parsed.transactions, { zone = got.values["--zone"], from = got.values["--from"],
    to = got.values["--to"] })
  if made == nil then return complain(why) end
  for _, skip in ipairs(parsed.skipped) do
    io.err("line " .. tostring(skip.line) .. ": " .. skip.reason)
  end
  print((assert(Json.encode_any({ months = Json.array(made.months), rows = made.rows, skipped = #parsed.skipped }))))
  return 0
end

local COMMANDS <const>: {string: Flags.Command} = {
  report = { about = "sum a CSV file by month, as JSON", usage = "[options] <file>", run = report, spec = {
    ["--zone"] = { value = "name", about = "the time zone of months and dates (UTC)" },
    ["--from"] = { value = "date", about = "leave out what is before this date" },
    ["--to"] = { value = "date", about = "leave out what is after this date" },
  } },
}

return function(argv: {string}): integer
  if argv[1] == "help" and argv[2] == nil then argv = { "help", "report" } end
  return Flags.main(argv, COMMANDS, "ledger")
end
