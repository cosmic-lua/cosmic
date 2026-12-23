--- Transactions read from CSV and summed by month.
local Csv = require("cosmic.csv")
local Time = require("cosmic.time")

--- Nanoseconds in a second.
local SECOND <const> = 1000000000

--- One transaction: `at` in whole seconds since 1970, `line` where its record starts.
local record Transaction
  line: integer
  at: integer
  cents: integer
  category: string
  note: string
end

--- One record refused.
local record Skip
  line: integer
  reason: string
end

local record Parsed
  transactions: {Transaction}
  skipped: {Skip}
end

--- What to count: dates in `zone`, UTC where nil, from `from` to `to`.
local record Options
  zone?: string
  from?: string
  to?: string
end

local record Month
  month: string
  mut total_cents: integer
  mut categories: mut {string: integer}
end

local record Report
  months: {Month}
  rows: integer
end

local record ledger
  type Transaction = Transaction
  type Skip = Skip
  type Parsed = Parsed
  type Options = Options
  type Month = Month
  type Report = Report
end

--- `text`, a decimal of at most two places, in cents; nil where it is none.
local function cents_of(text: string): integer?
  local sign, whole, places = text:match("^(%-?)(%d+)%.?(%d*)$")
  if sign == nil or whole == nil or places == nil or #places > 2 then return nil end
  if places == "" and text:sub(-1) == "." then return nil end
  local cents = math.tointeger(tonumber(whole .. (places .. "00"):sub(1, 2)))
  if cents == nil then return nil end
  return if sign == "-" then -cents else cents end
end

--- The transactions of the CSV `text` and the records it refuses, or nil and why it is no such file.
function ledger.parse(text: string): Parsed?, string
  local records, trouble = Csv.records(text)
  if records == nil then return nil, tostring(trouble) end
  local header = records[1]
  if header == nil or #header.fields ~= 4 or table.concat(header.fields, "\n") ~= "when\namount\ncategory\nnote" then
    return nil, "the header is not when,amount,category,note"
  end
  local transactions: mut {Transaction} = {}
  local skipped: mut {Skip} = {}
  for index = 2, #records do
    local row = assert(records[index])
    local when, amount, category, note = row.fields[1], row.fields[2], row.fields[3], row.fields[4]
    if when == nil or amount == nil or category == nil or note == nil or #row.fields ~= 4 then
      skipped[#skipped + 1] = { line = row.line, reason = "not four fields" }
    else
      local at, cents = Time.parse_rfc3339(when), cents_of(amount)
      if at == nil then
        skipped[#skipped + 1] = { line = row.line, reason = "the time is not RFC 3339" }
      elseif cents == nil then
        skipped[#skipped + 1] = { line = row.line, reason = "the amount is not a decimal of at most two places" }
      else
        transactions[#transactions + 1] = { line = row.line, at = at // SECOND, cents = cents, category = category,
          note = note }
      end
    end
  end
  return { transactions = transactions, skipped = skipped }, ""
end

--- The months of `transactions` that `options` takes in, or nil and why it cannot.
function ledger.summarize(transactions: {Transaction}, options: Options): Report?, string
  if options.zone == "" then return nil, "the time zone has no name" end
  local zone, unknown = Time.zone(options.zone or "UTC")
  if zone == nil then return nil, tostring(unknown) end
  for _, date in ipairs({ options.from or "2000-01-01", options.to or "2000-01-01" }) do
    local read, why = Time.parse_date(date)
    if read == nil then return nil, tostring(why) end
  end
  local months: mut {Month} = {}
  local by_name: mut {string: Month} = {}
  local rows = 0
  for _, tx in ipairs(transactions) do
    local date = Time.format_date(tx.at * SECOND, zone)
    if date >= (options.from or date) and date <= (options.to or date) then
      rows = rows + 1
      local name = date:sub(1, 7)
      local month = by_name[name]
      if month == nil then
        month = { month = name, total_cents = 0, categories = {} }
        by_name[name] = month
        months[#months + 1] = month
      end
      month.total_cents = month.total_cents + tx.cents
      month.categories[tx.category] = (month.categories[tx.category] or 0) + tx.cents
    end
  end
  table.sort(months, function(a: Month, b: Month): boolean return a.month < b.month end)
  return { months = months, rows = rows }, ""
end

return ledger
