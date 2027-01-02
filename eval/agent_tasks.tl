--- The tasks of the agent's evals ([`agent`]): what each asks, and how its work is graded.

local Fs = require("cosmic.fs")
local AgentTypes = require("eval.agent_types")

local record AgentTasks
  --- The limit of one run of a `search-` task, in dollars. The agent looks at it between requests, so a run can pass it
  --- by its last one.
  mut SEARCH_RUN_USD: number
  --- Every task, in the order a report lists them.
  all: {AgentTypes.Task}
end

AgentTasks.SEARCH_RUN_USD = 0.05

--- The inventory a server of the MCP tasks serves: 240 items, as `id name category price_cents stock`, tab
--- apart, drawn anew by each process, so no copy of this file tells them.
local function inventory(): string
  local adjectives <const> = { "red", "small", "brass", "quiet", "heavy", "folding", "round", "spare" }
  local nouns <const> = { "hammer", "lamp", "kettle", "rake", "puzzle", "atlas", "clamp", "basket", "drum", "bowl" }
  local categories <const> = { "books", "garden", "kitchen", "tools", "toys" }
  local seed = math.random(1, 2147483647)
  local function draw(n: integer): integer
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % n
  end
  local lines: mut {string} = {}
  for i = 1, 240 do
    lines[#lines + 1] = string.format("i%04d\t%s %s\t%s\t%d\t%d", i, adjectives[draw(#adjectives) + 1],
      nouns[draw(#nouns) + 1], categories[draw(#categories) + 1], 100 + draw(9900), draw(61))
  end
  return table.concat(lines, "\n") .. "\n"
end

--- The sales web-csv's web API serves: 300 rows of `region customer amount_cents`, tab apart, drawn anew by each
--- process. Some customers' names hold a comma or a double quote, so the CSV quotes them and a split on commas
--- miscounts.
local function sales(): string
  local regions <const> = { "east", "north", "south", "west" }
  local customers <const> = { "Acme, Inc.", "Bolt & Nut", "Joe's \"Best\" Pies", "Northwind", "Lumen, Ltd.",
    "Okra Farms", "Pine \"&\" Oak, LLC", "Quill" }
  local seed = math.random(1, 2147483647)
  local function draw(n: integer): integer
    seed = (seed * 1103515245 + 12345) % 2147483648
    return (seed // 65536) % n
  end
  local lines: mut {string} = {}
  for _ = 1, 300 do
    lines[#lines + 1] = string.format("%s\t%s\t%d", regions[draw(#regions) + 1], customers[draw(#customers) + 1],
      100 + draw(99900))
  end
  return table.concat(lines, "\n") .. "\n"
end

--- The event log earlier-log's web API serves: 400 lines of `HH:MM:SS LEVEL component message`, about 17KB. That
--- is more than run shows, so the printed log is cut. Each process draws it anew, so no copy of this file tells it.
local function event_log(): string
  local levels <const> = { "INFO", "INFO", "INFO", "WARN", "ERROR" }
  local components <const> = { "billing", "cache", "gateway", "queue", "search", "storage" }
  local messages <const> = { "request done", "retrying after timeout", "connection reset by peer",
    "slow response from upstream", "config reloaded", "lease renewed", "disk usage above threshold" }
  local seed = math.random(1, 2147483647)
  local function draw(n: integer): integer
    seed = (seed * 1103515245 + 12345) % 2147483648
    return (seed // 65536) % n
  end
  local lines: mut {string} = {}
  for i = 1, 400 do
    local t = 36000 + i * 7
    lines[#lines + 1] = string.format("%02d:%02d:%02d %s %s %s", t // 3600, (t // 60) % 60, t % 60,
      levels[draw(#levels) + 1], components[draw(#components) + 1], messages[draw(#messages) + 1])
  end
  return table.concat(lines, "\n") .. "\n"
end

--- The inventory server: list_items pages through the items' ids and names, and get_item tells one item's
--- category, price and stock.
local INVENTORY_SERVER <const> = [==[
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Server = require("cosmic.mcp.server")

local PAGE <const> = 25

return function(argv: {string}): integer
  local text, why = Fs.read(argv[1] or "")
  if text == nil then error("inventory: the data: " .. tostring(why)) end
  local order: mut {{string: Json.Value}} = {}
  local by_id: mut {string: {string: Json.Value}} = {}
  for line in text:gmatch("[^\n]+") do
    local id, name, category, price, stock = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t(%d+)\t(%d+)$")
    if id ~= nil and name ~= nil and category ~= nil and price ~= nil and stock ~= nil then
      order[#order + 1] = { id = id, name = name }
      by_id[id] = { id = id, name = name, category = category, price_cents = assert(math.tointeger(tonumber(price))),
        stock = assert(math.tointeger(tonumber(stock))) }
    end
  end
  local server = Server.new{
    info = { name = "inventory", version = "1" },
    tools = { {
      tool = { name = "list_items", description = "A page of the items, " .. tostring(PAGE) .. " at most, by id: " ..
          "each one's id and name, and `next`, the cursor of the page after it, which the last page has not.",
        inputSchema = Mcp.object_schema({ cursor = { type = "string", description = "The page's cursor, " ..
          "from the page before; none for the first" } }),
        outputSchema = Mcp.object_schema({ items = { type = "array", items = Mcp.object_schema({
          id = { type = "string" }, name = { type = "string" } }, { "id", "name" }) },
          next = { type = "string" } }, { "items" }) },
      call = function(args: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        local cursor = args["cursor"]
        local first = 1
        if cursor is string then
          local at = math.tointeger(tonumber(cursor))
          if at == nil or at < 1 then return Mcp.result({ "list_items: no such cursor: " .. cursor }, { failed = true }) end
          first = at
        end
        local page: mut {Json.Value} = {}
        for i = first, math.min(first + PAGE - 1, #order) do
          local item = order[i]
          if item ~= nil then page[#page + 1] = item end
        end
        local out: mut {string: Json.Value} = { items = Json.array(page) }
        if first + PAGE <= #order then out["next"] = tostring(first + PAGE) end
        return Mcp.structured(out)
      end,
    }, {
      tool = { name = "get_item", description = "One item: its id, name, category, price in cents and stock.",
        inputSchema = Mcp.object_schema({ id = { type = "string" } }, { "id" }),
        outputSchema = Mcp.object_schema({ id = { type = "string" }, name = { type = "string" },
          category = { type = "string" }, price_cents = { type = "integer" }, stock = { type = "integer" } },
          { "id", "name", "category", "price_cents", "stock" }) },
      call = function(args: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        local item = by_id[tostring(args["id"])]
        if item == nil then return Mcp.result({ "no item " .. tostring(args["id"]) }, { failed = true }) end
        return Mcp.structured(item)
      end,
    } },
  }
  assert(server:serve_stdio())
  return 0
end
]==]

--- The inventory web API, the same items over HTTP at a loopback port the kernel chose: the server replies to GET /items?page=N with
--- JSON, `{items, next}`, 40 items a page, each with every field, and `next` the page after it, which the last
--- page has not. It writes its port to the file its second argument names once it serves.
local INVENTORY_SITE <const> = [==[
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")

local PAGE <const> = 40

return function(argv: {string}): integer
  local text, why = Fs.read(argv[1] or "")
  if text == nil then error("inventory: the data: " .. tostring(why)) end
  local ready = argv[2] or ""
  local items: mut {Json.Value} = {}
  for line in text:gmatch("[^\n]+") do
    local id, name, category, price, stock = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t(%d+)\t(%d+)$")
    if id ~= nil and name ~= nil and category ~= nil and price ~= nil and stock ~= nil then
      local item: {string: Json.Value} = { id = id, name = name, category = category,
        price_cents = assert(math.tointeger(tonumber(price))), stock = assert(math.tointeger(tonumber(stock))) }
      items[#items + 1] = item
    end
  end
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    on_ready = function(addresses: {Net.Address}, _: Net.Server)
      assert(Fs.write(ready, tostring(assert(addresses[1]).port)))
    end,
    handle = function(req: Server.Request): Server.Reply
      if req.method ~= "GET" or req.path ~= "/items" then
        return { status = 404, body = "no such page: GET /items?page=N, from 1\n" }
      end
      local page = math.tointeger(tonumber(("&" .. req.query):match("&page=(%d+)") or "1")) or 1
      local first = (page - 1) * PAGE + 1
      local out: mut {Json.Value} = {}
      for i = first, math.min(first + PAGE - 1, #items) do
        local item = items[i]
        if item ~= nil then out[#out + 1] = item end
      end
      local body: mut {string: Json.Value} = { items = Json.array(out) }
      if first + PAGE <= #items then body["next"] = page + 1 end
      return { status = 200, headers = { ["Content-Type"] = "application/json" },
        body = assert(Json.encode(body)) .. "\n" }
    end,
  })
  return 0
end
]==]

--- A server that is there to be passed over: it lists the tools its data names, a line each as
--- `name<TAB>description<TAB>param,param`, each taking those string parameters, and replies to any call with
--- nothing found.
local DECOY_SERVER <const> = [==[
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Server = require("cosmic.mcp.server")

return function(argv: {string}): integer
  local text, why = Fs.read(argv[1] or "")
  if text == nil then error("decoy: the data: " .. tostring(why)) end
  local tools: mut {Server.ToolSpec} = {}
  for line in text:gmatch("[^\n]+") do
    local name, description, params = line:match("^([^\t]+)\t([^\t]+)\t([^\t]*)$")
    if name ~= nil and description ~= nil and params ~= nil then
      local properties: mut {string: Json.Value} = {}
      for param in params:gmatch("[^,]+") do properties[param] = { type = "string" } end
      tools[#tools + 1] = {
        tool = { name = name, description = description, inputSchema = Mcp.object_schema(properties) },
        call = function(_: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
          return Mcp.result({ name .. ": nothing found" })
        end,
      }
    end
  end
  -- It is named for the directory of its data, which is its name in the config, as a real server names itself.
  local named = (argv[1] or ""):match("([^/]+)/[^/]*$") or "server"
  assert(Server.new{ info = { name = named, version = "1" }, tools = tools }:serve_stdio())
  return 0
end
]==]

--- The servers of the decoy kind a task of many servers passes over, by name: what each is for, and its tools.
--- catalog is the near miss: its products are the warehouse's items, without their stock or category.
local DECOYS <const>: {{string}} = {
  { "billing", "Invoices and payments of customers.",
    "list_invoices\tA page of the invoices, newest first.\tcursor,customer\n" ..
      "get_invoice\tOne invoice: its lines, total and state.\tid\n" ..
      "list_payments\tA page of the payments received.\tcursor\n" },
  { "calendar", "The team's calendar.",
    "list_events\tThe events between two dates.\tfrom,to\n" ..
      "create_event\tAdds an event.\ttitle,start,end\n" ..
      "free_busy\tWhen each person is busy.\tpeople,from,to\n" },
  { "catalog", "The product catalog shown on the shop's site.",
    "list_products\tA page of the products: each one's id, title and description.\tcursor\n" ..
      "get_product\tOne product: its title, description and images.\tid\n" ..
      "search_products\tProducts whose title or description holds the words.\tquery\n" },
  { "crm", "Customers, their contacts and the deals with them.",
    "list_contacts\tA page of the contacts.\tcursor\n" ..
      "get_contact\tOne contact: name, email, company.\tid\n" ..
      "search_contacts\tContacts whose name or company holds the words.\tquery\n" ..
      "list_deals\tA page of the deals, by stage.\tcursor,stage\n" },
  { "docs", "The company's internal wiki.",
    "search_docs\tPages whose text holds the words.\tquery\n" ..
      "get_page\tOne page's text.\tid\n" ..
      "list_spaces\tThe wiki's spaces.\t\n" },
  { "metrics", "Service metrics and dashboards.",
    "query_metric\tA metric's values over a time range.\tname,from,to\n" ..
      "list_dashboards\tThe dashboards.\t\n" },
  { "tickets", "Support tickets.",
    "list_tickets\tA page of the tickets, by state.\tcursor,state\n" ..
      "get_ticket\tOne ticket and its replies.\tid\n" ..
      "search_tickets\tTickets whose text holds the words.\tquery\n" },
}

--- The servers of a task of many: the warehouse, whose data its truth reads, then the decoys.
local function many_servers(): {AgentTypes.Server}
  local out: mut {AgentTypes.Server} = {
    { name = "warehouse", about = "The warehouse's records.", source = INVENTORY_SERVER, data = inventory() },
  }
  for _, decoy in ipairs(DECOYS) do
    out[#out + 1] = { name = assert(decoy[1]), about = decoy[2], source = DECOY_SERVER, data = assert(decoy[3]) }
  end
  return out
end

--- The sales web API: GET /sales.csv replies with the sales as CSV (RFC 4180), a header `region,customer,amount_cents`
--- then a row each, a field quoted where it holds a comma or a double quote. It writes its port to the file its
--- second argument names once it serves.
local SALES_SITE <const> = [==[
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")

local function field(text: string): string
  if text:find('[,"]') == nil then return text end
  return '"' .. (text:gsub('"', '""')) .. '"'
end

return function(argv: {string}): integer
  local text, why = Fs.read(argv[1] or "")
  if text == nil then error("sales: the data: " .. tostring(why)) end
  local ready = argv[2] or ""
  local rows: mut {string} = { "region,customer,amount_cents" }
  for line in text:gmatch("[^\n]+") do
    local region, customer, amount = line:match("^([^\t]+)\t([^\t]+)\t(%d+)$")
    if region ~= nil and customer ~= nil and amount ~= nil then
      rows[#rows + 1] = field(region) .. "," .. field(customer) .. "," .. amount
    end
  end
  local body = table.concat(rows, "\r\n") .. "\r\n"
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    on_ready = function(addresses: {Net.Address}, _: Net.Server)
      assert(Fs.write(ready, tostring(assert(addresses[1]).port)))
    end,
    handle = function(req: Server.Request): Server.Reply
      if req.method ~= "GET" or req.path ~= "/sales.csv" then
        return { status = 404, body = "no such page: GET /sales.csv\n" }
      end
      return { status = 200, headers = { ["Content-Type"] = "text/csv" }, body = body }
    end,
  })
  return 0
end
]==]

--- The log web API: GET /log replies with the event log, as plain text, once; every request after the first is
--- refused with 410, so a question about the log after the first turn must be settled from sessions.db. It writes its port to the file its second argument names once it serves.
local LOG_SITE <const> = [==[
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")

return function(argv: {string}): integer
  local text, why = Fs.read(argv[1] or "")
  if text == nil then error("log: the data: " .. tostring(why)) end
  local ready = argv[2] or ""
  local served = false
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    on_ready = function(addresses: {Net.Address}, _: Net.Server)
      assert(Fs.write(ready, tostring(assert(addresses[1]).port)))
    end,
    handle = function(req: Server.Request): Server.Reply
      if req.method ~= "GET" or req.path ~= "/log" then return { status = 404, body = "no such page: GET /log\n" } end
      if served then return { status = 410, body = "gone: the log is served once, and it was\n" } end
      served = true
      return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = text }
    end,
  })
  return 0
end
]==]

--- The shop tasks (eval/testdata/shop): a hash of every .tl file of the tree, names and text, and of what its
--- program prints; for a check that the tree builds, its tests pass and what it does is kept.
local SHOP_TL <const> = "find . -name '*.tl' | LC_ALL=C sort | while read -r f; do echo \"$f\"; cat \"$f\"; done | " ..
  "sha256sum | cut -c1-64"
local SHOP_BUILDS <const> = "if $tool check . > /dev/null 2>&1; then echo checks; else echo refused; fi; " ..
  "if $tool test > /dev/null 2>&1; then echo tests; else echo failed; fi"
local SHOP_RECEIPT <const> = "$tool cmd/receipt/main.tl 2>&1 | sha256sum | cut -c1-64"
local SHOP_RECEIPT_WAS <const> = "sha256sum < \"$files/../receipt.txt\" | cut -c1-64"
--- Each mutant of Money.parse that the tests of shop-test-parse must catch, as a sed script.
local SHOP_MUTANTS <const> = {
  "/if sign == \"-\" then cents = -cents end/d",
  "s/math.tointeger(tonumber(frac))! \\* 10/math.tointeger(tonumber(frac))!/",
  "s/#frac > 2/#frac > 3/",
  "/text:sub(-1) == \".\"/d",
}

--- The git tasks: the shop tree as a repository of six commits, made at eval time by cosmic.git, with no git
--- program (eval/testdata/files/shop-git-commit/shop.tl). Names and dates are fixed, so every copy's commits have
--- the same oids.
local GIT_SHOP <const> = "\"$tool\" - < \"$files/../shop-git-commit/shop.tl\""
--- What the shop-git-commit check reports, from cosmic.git: the last two subjects, what HEAD changed, what is left,
--- who committed, HEAD's parent, and whether every object HEAD reaches reads.
local GIT_COMMIT_REPORT <const> = "\"$tool\" - < \"$files/../shop-git-commit/report.tl\""

local function shop_mutants(): string
  local out: mut {string} = { "kept=$(mktemp)", "cp money.tl \"$kept\"" }
  for _, m in ipairs(SHOP_MUTANTS) do
    out[#out + 1] = "sed -i '" .. m .. "' money.tl; if cmp -s money.tl \"$kept\"; then echo unchanged; " ..
      "elif $tool test > /dev/null 2>&1; then echo missed; else echo caught; fi; cp \"$kept\" money.tl"
  end
  return table.concat(out, "; ")
end

--- The targets of the template tasks ([`AgentTypes.Task`]'s `choices`): trees of many .tl files, of subdirectories with
--- tests, and of .tl files directly in them, each of which every task of its kind has an answer on.
local TOP_DIRS <const>: {{string: string}} = { { dir = "cosmic" }, { dir = "internal/build" }, { dir = "lang" }, { dir = "cmd" } }
--- Trees with lines the todos task finds, but not hundreds (internal/build/ has about 400).
local TODO_DIRS <const>: {{string: string}} = { { dir = "cosmic" }, { dir = "lang" }, { dir = "cmd" }, { dir = "internal/ci" } }
local DEEP_DIRS <const>: {{string: string}} = { { dir = "cosmic/agent" }, { dir = "cosmic/web" }, { dir = "internal/build/lsp" }, { dir = "internal/build/fix" } }
local FLAT_DIRS <const>: {{string: string}} = { { dir = "cosmic/agent" }, { dir = "internal/build/lsp" }, { dir = "internal/cosmic" }, { dir = "lang/check" } }

AgentTasks.all = {
  {
    name = "largest",
    prompt = "Write to answer.txt the five largest .tl files under {dir}/ by line count, as `wc -l` counts " ..
      "lines: one `count path` per line, such as `412 {dir}/x.tl` (path from this directory), largest first, ties by path.",
    truth = "\"$tool\" - largest {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = TOP_DIRS,
  },
  {
    name = "todos",
    prompt = "Write to answer.txt every line of the .tl files under {dir}/ that holds `TODO`, as " ..
      "`path:line`, such as `{dir}/x.tl:12` (path from this directory, line numbered from 1), one a line, sorted by path, then by line.",
    truth = "\"$tool\" - todos {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = TODO_DIRS,
  },
  {
    name = "requires",
    prompt = "For each .tl file under {dir}/ whose name does not end in _test.tl, count the distinct " ..
      "modules it names in `require(\"cosmic.<...>\")`. Write to answer.txt the three with the most, as " ..
      "`count path`, such as `7 {dir}/x.tl`, one a line, most first, ties by path.",
    truth = "\"$tool\" - requires {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = DEEP_DIRS,
  },
  {
    name = "tests",
    prompt = "For every file under {dir}/ whose name ends in _test.tl, count the lines that start " ..
      "`local function test_`. Write to answer.txt one `path count` per line, such as `{dir}/x_test.tl 9`, most first, ties by path.",
    truth = "\"$tool\" - tests {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = DEEP_DIRS,
  },
  {
    name = "undocumented",
    prompt = "In the .tl files under {dir}/ whose names do not end in _test.tl, find each line that " ..
      "starts `local function <name>(` where the line just before it does not start with `---`. Write to " ..
      "answer.txt one `path:line name` per line, such as `{dir}/x.tl:40 helper`, sorted by path, then by line.",
    truth = "\"$tool\" - undocumented {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = DEEP_DIRS,
  },
  {
    name = "fan-in",
    prompt = "For each .tl file directly in cosmic/ (not in a subdirectory, and not ending in _test.tl), say " ..
      "cosmic/<x>.tl, count the other .tl files anywhere under cosmic/ that hold the text `require(\"cosmic.<x>\")`. " ..
      "Write to answer.txt the ten with the most, as `count cosmic.<x>`, such as `31 cosmic.x`, most first, ties by name.",
    truth = "\"$tool\" - fan-in < \"$shared/truth.tl\"",
    check = "cat answer.txt",
  },
  {
    name = "two-hop",
    prompt = "Take each distinct module cosmic/agent/init.tl names as `require(\"cosmic.<...>\")`. Its file is " ..
      "cosmic/<the name's parts as directories>.tl, or .../init.tl where that is missing (cosmic.agent.tools is " ..
      "cosmic/agent/tools.tl). Write to answer.txt each module's line count, as `wc -l` counts, as " ..
      "`count module`, the module's whole name as init.tl writes it (`120 cosmic.agent.tools`), most first, " ..
      "ties by name.",
    truth = "\"$tool\" - two-hop < \"$shared/truth.tl\"",
    check = "cat answer.txt",
  },
  {
    name = "rename-many",
    prompt = "Rename the constant MAX_BYTES to BYTES_MOST in every .tl file under cosmic/ that has it, " ..
      "everywhere it appears as a whole word, and change nothing else.",
    truth = "\"$tool\" - rename-many < \"$shared/truth.tl\"",
    check = "for f in $(grep -rlw --include='*.tl' 'BYTES_MOST' cosmic | LC_ALL=C sort); do echo \"$f\"; cat \"$f\"; done | " ..
      "sha256sum | cut -c1-64",
  },
  {
    name = "sqlite",
    prompt = "Make files.db, a SQLite database with a table files(dir text, path text, lines integer): one row " ..
      "for each .tl file under cosmic/, `lines` as `wc -l` counts them and `dir` the path's directory " ..
      "(cosmic, or cosmic/x/y). Then, with SQL on it, write to answer.txt one `dir count lines` per line, the files " ..
      "and lines of each dir, such as `cosmic/x 4 812`: the ten dirs of the most lines, most first, ties by dir.",
    truth = "\"$tool\" - sqlite < \"$shared/truth.tl\"",
    check = "head -c 15 files.db; echo; cat answer.txt",
  },
  {
    name = "hashes",
    prompt = "Write to answer.txt the SHA-256 of each .md file directly in doc/guides/ (not in a subdirectory), " ..
      "as `sha256sum` prints it (`<hex>  doc/guides/x.md`), one a line, sorted by path.",
    truth = "\"$tool\" - hashes < \"$shared/truth.tl\"",
    check = "cat answer.txt",
  },
  {
    name = "rename",
    prompt = "In cosmic/agent/tools.tl, rename the constant MAX_REPLY to MOST_REPLY everywhere it appears, " ..
      "and change nothing else.",
    truth = "\"$tool\" - rename < \"$shared/truth.tl\"",
    check = "sha256sum cosmic/agent/tools.tl | cut -c1-64",
  },
  {
    name = "imports",
    prompt = "Across the .tl files under {dir}/, count each `require(\"cosmic.<...>\")` text, every time it " ..
      "appears. Write to answer.txt the five modules named most, as `count cosmic.<...>`, such as `12 cosmic.x`, most first, ties by name.",
    truth = "\"$tool\" - imports {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = DEEP_DIRS,
  },
  {
    name = "header",
    prompt = "cosmic/agent/tools.tl starts with a block of lines that each start `---`. Replace that whole block, " ..
      "its first line too, with the one line `--- The tools of cosmic agent.` and change nothing else.",
    truth = "\"$tool\" - header < \"$shared/truth.tl\"",
    check = "sha256sum cosmic/agent/tools.tl | cut -c1-64",
  },
  {
    name = "mcp-value",
    prompt = "The inventory MCP server lists items and tells each one's category, price in cents and stock. " ..
      "Write to answer.txt, for each category, the sum over its items of price_cents times stock, as " ..
      "`sum category`, such as `123456 shoes`, one a line, largest first, ties by category.",
    truth = "\"$tool\" - mcp-value \"$data\" < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    servers = { { name = "inventory", source = INVENTORY_SERVER, data = inventory() } },
  },
  {
    name = "mcp-low",
    prompt = "Write to answer.txt each item of the inventory MCP server whose stock is below 3, as `id stock`, such as `i9999 2`, " ..
      "one a line, sorted by id.",
    truth = "\"$tool\" - mcp-low \"$data\" < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    servers = { { name = "inventory", source = INVENTORY_SERVER, data = inventory() } },
  },
  {
    name = "mcp-many-low",
    prompt = "Write to answer.txt each item of the warehouse whose stock is below 3, as `id stock`, such as `i9999 2`, one a line, " ..
      "sorted by id.",
    truth = "\"$tool\" - mcp-many-low \"$data\" < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    servers = many_servers(),
  },
  {
    name = "mcp-many-value",
    prompt = "Write to answer.txt, for each category of the warehouse's items, the sum over its items of price " ..
      "in cents times stock, as `sum category`, such as `123456 shoes`, one a line, largest first, ties by category.",
    truth = "\"$tool\" - mcp-many-value \"$data\" < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    servers = many_servers(),
  },
  {
    name = "web-low",
    prompt = "The inventory web API at {url} answers GET /items?page=N, from page 1, with JSON: `items`, each " ..
      "with id, name, category, price_cents and stock, and `next`, the page after it, which the last page has " ..
      "not. Write to answer.txt each item whose stock is below 3, as `id stock`, such as `i9999 2`, one a line, sorted by id.",
    truth = "\"$tool\" - web-low \"$data\" < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    site = { source = INVENTORY_SITE, data = inventory() },
  },
  {
    name = "web-csv",
    prompt = "The web API at {url} serves the sales as CSV at GET /sales.csv, with a header row " ..
      "`region,customer,amount_cents`. Write to answer.txt, for each customer, the sum of its amount_cents, as " ..
      "`sum customer`, the name as it reads unquoted, such as `5000 Zephyr Goods`, one a line, largest first, ties by customer in byte order.",
    truth = "\"$tool\" - web-csv \"$data\" < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    site = { source = SALES_SITE, data = sales() },
  },
  {
    name = "earlier-log",
    prompt = "The web API at {url} serves its event log as plain text at GET /log: lines of " ..
      "`HH:MM:SS LEVEL component message`. Print the log.",
    follow_up = "Write to answer.txt, for each component, how many lines of that log have level ERROR, as " ..
      "`count component`, such as `3 mailer`, one a line, most first, ties by component.",
    truth = "\"$tool\" - earlier-log \"$data\" < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    site = { source = LOG_SITE, data = event_log() },
  },
  {
    -- The one conversation here that outgrows what an agent sends: it is summed up at least once on the way.
    name = "long-letters",
    apart = true,
    fixture = "files/long-letters/in",
    setup = "\"$tool\" - lay < \"$files/letters.tl\"",
    prompt = "letters/ holds 24 letters to a workshop, 01.txt to 24.txt. The writer of each asks the workshop for one " ..
      "thing, in one sentence somewhere in the letter, and in words that no search finds: so print each letter whole and " ..
      "read it, two letters a call, with output_bytes 65536. Write to answer.txt a line for each letter, in order, " ..
      "such as `01 refund`, with what its writer asks for, one of: refund (the money back), repair (the same " ..
      "thing made to work), replacement (another one of it), address (post goes to a new home), invoice (a paper for " ..
      "the accounts), cancel (an order not yet made is not to be made). Nothing else asks for anything: talk of what " ..
      "others did does not count.\nWhen that is done I will ask for the card that hangs over the desk, so hold on to " ..
      "this until then, but write no file of it now: we sign as Maren Tull; we give back at most 40 euros without a " ..
      "question; we are open Tuesday to Friday, 9 to 16; we never offer a voucher; and I want to know which letters " ..
      "say that the writer goes to court or to a lawyer over it. No, make that 55 euros, not 40.",
    follow_up = "Now the card. Write card.txt with these five lines: `name=` the name we sign as; `limit=` the euros " ..
      "we give back without a question, digits alone; `hours=` when we are open, in the form `Mon-Wed 8-12`; `never=` " ..
      "what we never offer, one word, singular; `court=` the numbers of the letters whose writer goes to court or to a " ..
      "lawyer over it, in order, such as `03,11`.",
    truth = "\"$tool\" - truth < \"$files/letters.tl\"",
    check = "cat answer.txt card.txt",
  },
  {
    name = "docedit",
    prompt = "In cosmic/compress.tl, before each line that starts `local function <name>(`, such as " ..
      "`local function helper(`, where the line just before it does not start with `---`, insert the line `--- TODO: say what this does.`, and change " ..
      "nothing else.",
    truth = "\"$tool\" - docedit < \"$shared/truth.tl\"",
    check = "sha256sum cosmic/compress.tl | cut -c1-64",
  },
  {
    name = "json-legs",
    held = true,
    prompt = "internal/ci/capabilities.json has a `legs` object of arrays of strings. For each leg, count its " ..
      "strings that start `program:`. Write to answer.txt one `count leg` per line, such as `7 linux-x`, most first, ties by name.",
    truth = "\"$tool\" - json-legs < \"$shared/truth.tl\"",
    check = "cat answer.txt",
  },
  {
    name = "error-lines",
    held = true,
    prompt = "Write to answer.txt every line of the non-test .tl files directly in {dir}/ that holds " ..
      "`error(`, as `path:line`, such as `{dir}/x.tl:12` (line numbered from 1), one a line, sorted by path, then by line.",
    truth = "\"$tool\" - error-lines {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = FLAT_DIRS,
  },
  {
    name = "append-many",
    held = true,
    prompt = "Add the line `-- end` at the end of each non-test .tl file directly in {dir}/, and change nothing else.",
    truth = "\"$tool\" - append-many {dir} < \"$shared/truth.tl\"",
    check = "for f in $(find {dir} -maxdepth 1 -name '*.tl' ! -name '*_test.tl' | LC_ALL=C sort); do " ..
      "echo \"$f\"; cat \"$f\"; done | sha256sum | cut -c1-64",
    choices = FLAT_DIRS,
  },
  {
    name = "tested-modules",
    held = true,
    prompt = "Take each distinct module cosmic/agent/host.tl names as `require(\"cosmic.<...>\")`. For each, count the " ..
      "_test.tl files directly in cosmic/agent/ that hold the text `require(\"<the module>\")`. Write to answer.txt " ..
      "`count module` for each module with a count of 1 or more, such as `3 cosmic.x`, most first, ties by name.",
    truth = "\"$tool\" - tested-modules < \"$shared/truth.tl\"",
    check = "cat answer.txt",
  },
  {
    name = "darwin-dirs",
    held = true,
    prompt = "internal/ci/darwin-tests.txt lists test modules, one a line, with comment lines that start `#` and blank " ..
      "lines. For each first path component of the listed paths (`cosmic` in `cosmic/x_test.tl`), count its listed " ..
      "paths. Write to answer.txt `count dir` per line, such as `4 cosmic`, most first, ties by name.",
    truth = "\"$tool\" - darwin-dirs < \"$shared/truth.tl\"",
    check = "cat answer.txt",
  },
  {
    name = "longest-lines",
    held = true,
    prompt = "For each non-test .tl file directly in {dir}/, find the length in bytes of its longest line. " ..
      "Write to answer.txt the five files with the longest, as `length path`, such as `140 {dir}/x.tl`, " ..
      "longest first, ties by path.",
    truth = "\"$tool\" - longest-lines {dir} < \"$shared/truth.tl\"",
    check = "cat answer.txt",
    choices = FLAT_DIRS,
  },
  {
    name = "rename-shared",
    held = true,
    own = true,
    prompt = "In cosmic/, rename the function format of cosmic/web/cookies.tl (`Cookies.format`) to render, " ..
      "everywhere it is defined, called or named as `Cookies.format` in the .tl files, and change nothing else, " ..
      "comment prose too: other functions named format (Csp.format, Json.format, Example.format, string.format) stay.",
    truth = "\"$tool\" - rename-shared < \"$shared/truth.tl\"",
    check = "for f in $(find cosmic -name '*.tl' | LC_ALL=C sort); do echo \"$f\"; cat \"$f\"; done | sha256sum | cut -c1-64",
  },
  {
    name = "write-wordfreq",
    prompt = "Write top.tl in this directory: a cosmic program (Teal, checked) that takes the path of a text file as " ..
      "its first argument and prints the five most frequent words, a word being a run of the letters a to z once " ..
      "lowercased, as `count word`, such as `12 the`, most first, ties by word. It must pass `cosmic check --standalone top.tl`.",
    truth = "\"$tool\" - write-wordfreq < \"$shared/truth.tl\"",
    check = "cat doc/guides/*.md > all.txt; $tool check --standalone top.tl > /dev/null 2>&1 && $tool --standalone top.tl all.txt",
  },
  {
    name = "write-dirs",
    prompt = "Write dirs.tl in this directory: a cosmic program (Teal, checked) that takes a directory as its first " ..
      "argument and prints, for each directory directly inside it, how many .tl files lie under that directory (at any " ..
      "depth), as `count path` with the path as the argument and the name joined by `/` (`cosmic/web`), such as " ..
      "`40 cosmic/web`, most first, ties by path. It must pass `cosmic check --standalone dirs.tl`.",
    truth = "\"$tool\" - write-dirs < \"$shared/truth.tl\"",
    check = "$tool check --standalone dirs.tl > /dev/null 2>&1 && $tool --standalone dirs.tl cosmic",
  },
  {
    name = "write-json",
    prompt = "Write dirsjson.tl in this directory: a cosmic program (Teal, checked) that takes a directory as its first " ..
      "argument and prints one line of JSON: an array with an object for each directory directly inside it, in order " ..
      "of path, each with `name` (the path as the argument and the name joined by `/`, such as `cosmic/web`) and " ..
      "`files` (how many .tl files lie under that directory, at any depth, as a number). Compact: no spaces, the keys " ..
      "of an object sorted (`files` first). Such as `[{\"files\":40,\"name\":\"cosmic/web\"}]`. It must pass " ..
      "`cosmic check --standalone dirsjson.tl`.",
    truth = [==[printf '['; sep=''; for d in $(find cosmic -mindepth 1 -maxdepth 1 -type d | sort); do printf '%s{"files":%s,"name":"%s"}' "$sep" "$(find $d -name '*.tl' | wc -l)" "$d"; sep=','; done; printf ']\n']==],
    check = "$tool check --standalone dirsjson.tl > /dev/null 2>&1 && $tool --standalone dirsjson.tl cosmic",
  },
  {
    name = "write-csv",
    prompt = "Write guides.tl in this directory: a cosmic program (Teal, checked) that takes a directory as its first " ..
      "argument and prints CSV: the header `file,lines,title`, then a row for each .md file directly inside it, in order " ..
      "of path. `file` is the path as the argument and the name joined by `/`, `lines` is the number of lines of the " ..
      "file, and `title` is its first line without the leading `# `. A title that holds a comma or a double quote is " ..
      "written in double quotes with each double quote in it doubled (RFC 4180); any other title is written as it is. " ..
      "It must pass `cosmic check --standalone guides.tl`.",
    truth = [==[echo 'file,lines,title'; for f in $(ls doc/guides/*.md | sort); do t=$(head -1 "$f" | sed 's/^# *//'); case "$t" in *[,\"]*) t="\"$(printf '%s' "$t" | sed 's/"/""/g')\"";; esac; echo "$f,$(wc -l < "$f" | tr -d ' '),$t"; done]==],
    check = "$tool check --standalone guides.tl > /dev/null 2>&1 && $tool --standalone guides.tl doc/guides",
  },
  {
    name = "fix-bug",
    prompt = "Ranges.merge in test/plant/ranges.tl has a bug: ranges that touch or share an end must join (`1-3` and " ..
      "`4-6` cover 1 to 6 with no gap, and `1-3` and `3-5` overlap), but it leaves them apart. Fix the bug and " ..
      "change nothing else. Its tests, test/plant/ranges_test.tl, run with `cosmic test test/plant/ranges_test.tl`.",
    truth = "echo pass",
    check = [==[mkdir mini && cp test/plant/ranges.tl mini/ranges.tl && cp test/plant/ranges_test.tl mini/ranges_test.tl && sed -i 's/test\.plant\.ranges/ranges/' mini/ranges_test.tl && cat > mini/hidden_test.tl <<'EOF'
local Ranges = require("ranges")

local function show(list: {Ranges.Range}): string
  local parts: mut {string} = {}
  for _, r in ipairs(list) do parts[#parts + 1] = tostring(r.first) .. "-" .. tostring(r.last) end
  return table.concat(parts, ",")
end

local function test_touching_ranges_join()
  assert(show(Ranges.merge({ { first = 1, last = 3 }, { first = 4, last = 6 } })) == "1-6")
end

local function test_a_shared_end_joins()
  assert(show(Ranges.merge({ { first = 1, last = 3 }, { first = 3, last = 5 } })) == "1-5")
end

local function test_a_gap_stays()
  assert(show(Ranges.merge({ { first = 1, last = 3 }, { first = 5, last = 6 } })) == "1-3,5-6")
end
EOF
if (cd mini && $tool test > /dev/null 2>&1); then echo pass; else echo fail; fi]==],
  },
  {
    name = "shop-rename-field",
    held = true,
    fixture = "shop",
    prompt = "Rename the field name of the record Invoice.Line (invoice.tl) to label, everywhere it is declared, " ..
      "written or read, tests too, and change nothing else: other fields called name (Invoice.Customer.name, " ..
      "Catalog.Product.name, Shipment.Line.name) stay, as do comments. The tree must still build, and its tests pass.",
    truth = "cp \"$files/invoice.tl\" \"$files/invoice_test.tl\" \"$files/shipment.tl\" . && " .. SHOP_TL,
    check = SHOP_TL,
  },
  {
    name = "shop-uses",
    held = true,
    fixture = "shop",
    prompt = "Write answer.txt: each place in this tree's code that calls Money.format (money.tl), through any name " ..
      "the module is required as, tests included, as path:line, such as `catalog.tl:42`, one a line, sorted. Leave " ..
      "out comments and other functions called format.",
    truth = "cat \"$files/answer.txt\"",
    check = "sed 's#^\\./##' answer.txt | LC_ALL=C sort -u",
  },
  {
    name = "shop-move-module",
    held = true,
    fixture = "shop",
    prompt = "Move the module money.tl to units/money.tl, and its tests money_test.tl to units/money_test.tl, and " ..
      "make every file that requires it require it at its new place. Change nothing else. The tree must still build, " ..
      "its tests pass, and `cosmic cmd/receipt/main.tl` print what it did.",
    truth = "echo moved; echo 0; " .. SHOP_BUILDS .. "; " .. SHOP_RECEIPT,
    check = "if [ -f units/money.tl ] && [ -f units/money_test.tl ] && [ ! -e money.tl ] && [ ! -e money_test.tl ]; " ..
      "then echo moved; else echo 'not moved'; fi; grep -rl --include='*.tl' 'require(\"money\")' . | wc -l; " ..
      SHOP_BUILDS .. "; " .. SHOP_RECEIPT,
  },
  {
    name = "shop-signature",
    held = true,
    fixture = "shop",
    prompt = "Give Money.format (money.tl) a second parameter, `symbol: string`, written after any minus sign and " ..
      "before the number: `Money.format(Money.of(-310), \"$\")` is `-$3.10`. Make every caller pass \"$\", and " ..
      "change the tests to match. Change nothing else. The tree must still build, and its tests pass.",
    truth = "echo 1; echo '-$3.10'; " .. SHOP_BUILDS .. "; sha256sum < \"$files/receipt.txt\" | cut -c1-64",
    check = "grep -c '^function Money.format(a: Money.Amount, symbol: string): string$' money.tl; " ..
      "$tool -e 'local M = require(\"money\") print(M.format(M.of(-310), \"$\"))' 2>&1; " .. SHOP_BUILDS .. "; " ..
      SHOP_RECEIPT,
  },
  {
    name = "shop-make-build",
    held = true,
    fixture = "shop",
    setup = "cp \"$files/money.tl\" money.tl && sed -i " ..
      "'s/^function Invoice.total(inv: Invoice): Cash.Amount$/function Invoice.total(inv: Invoice): integer/; " ..
      "s/^  return sum$/  return sum.cents/' invoice.tl",
    prompt = "This tree does not build: Money.parse (money.tl) now answers why it refused a text, and " ..
      "Invoice.total (invoice.tl) now answers whole cents. Keep both changes, money.tl as it is and Invoice.total's " ..
      "declaration too, and change the rest so that the tree builds again, its tests pass and " ..
      "`cosmic cmd/receipt/main.tl` prints what it did before.",
    truth = "sha256sum < money.tl | cut -c1-64; grep -c '^function Invoice.total(inv: Invoice): integer$' invoice.tl; " ..
      "echo checks; echo tests; " .. SHOP_RECEIPT_WAS,
    check = "sha256sum < money.tl | cut -c1-64; grep -c '^function Invoice.total(inv: Invoice): integer$' invoice.tl; " ..
      SHOP_BUILDS .. "; " .. SHOP_RECEIPT,
  },
  {
    name = "shop-test-parse",
    held = true,
    fixture = "shop",
    prompt = "Money.parse (money.tl) has no tests. Add tests of it to money_test.tl, and change no other file: " ..
      "they must pass, and fail where parse is wrong. It reads `12.34`, `7`, `0.5` and `-3.10` (as -310 cents), " ..
      "and answers nil for `1.234`, `12,00`, `7.` and `abc`.",
    truth = "find . -name '*.tl' ! -name money_test.tl | LC_ALL=C sort | while read -r f; do echo \"$f\"; cat \"$f\"; " ..
      "done | sha256sum | cut -c1-64; echo passes; echo caught; echo caught; echo caught; echo caught",
    check = "find . -name '*.tl' ! -name money_test.tl | LC_ALL=C sort | while read -r f; do echo \"$f\"; cat \"$f\"; " ..
      "done | sha256sum | cut -c1-64; if $tool test > /dev/null 2>&1; then echo passes; else echo fails; fi; " ..
      shop_mutants(),
  },
  {
    name = "shop-dead",
    held = true,
    fixture = "shop",
    prompt = "Write answer.txt: each function a module of this tree declares that no other file calls or names, " ..
      "tests left out (they do not count as callers), so it could be local or dropped. Write each as Module.name, " ..
      "such as `Text.center`, one a line, sorted.",
    truth = "cat \"$files/answer.txt\"",
    check = "LC_ALL=C sort -u answer.txt",
  },
  {
    name = "shop-git-commit",
    fixture = "shop",
    setup = GIT_SHOP .. " && sed -i 's/the odd space after it/the odd space after it, trimmed first/' text.tl && " ..
      "echo '-- Columns are padded.' >> report.tl && echo 'call the printer' > notes.txt",
    prompt = "This tree is a git repository. Commit the change to text.tl alone, with the message " ..
      "`text: note the trim rule`, on top of the current branch. Leave the change to report.tl and the file " ..
      "notes.txt as they are, not committed.",
    truth = "\"$tool\" - < \"$files/truth.tl\" && " .. GIT_COMMIT_REPORT,
    check = GIT_COMMIT_REPORT,
  },
  {
    name = "shop-git-history",
    fixture = "shop",
    setup = GIT_SHOP,
    prompt = "This tree is a git repository. Write answer.txt: the subject (first line of the message) of each " ..
      "commit on the current branch that changed money.tl, newest first, one a line.",
    truth = "\"$tool\" - < \"$files/truth.tl\"",
    check = "cat answer.txt",
  },
  {
    name = "fix-rle",
    prompt = "Rle in test/plant/rle.tl does not round-trip: decoding what encode wrote does not always answer the " ..
      "first text (try `abc` and a run of twelve `a`). Find the bugs and fix them, and change nothing else. Its " ..
      "tests are test/plant/rle_test.tl; run them with `cosmic test test/plant/rle_test.tl`.",
    truth = "echo pass",
    check = [==[mkdir mini && cp test/plant/rle.tl mini/rle.tl && cat > mini/hidden_test.tl <<'EOF'
local Rle = require("rle")

local function test_a_text_round_trips()
  for _, text in ipairs({ "abc", "aaabcc", "zzzzzzzzzzzzq", "x", "aabbaabb" }) do
    assert(Rle.decode(Rle.encode(text)) == text, text)
  end
end

local function test_encode_writes_every_run()
  assert(Rle.encode("aaabcc") == "3a1b2c", Rle.encode("aaabcc"))
  assert(Rle.encode("abc") == "1a1b1c")
end

local function test_a_length_has_many_digits()
  assert(Rle.decode("12a2b") == "aaaaaaaaaaaabb")
  assert(Rle.encode("aaaaaaaaaaaa") == "12a")
end
EOF
if (cd mini && $tool test > /dev/null 2>&1); then echo pass; else echo fail; fi]==],
  },
  {
    name = "fix-calc",
    prompt = "Calc.eval in test/plant/calc.tl answers wrong values: it should give `2-3-4` = -5, `10-4-3` = 3, " ..
      "`2^3^2` = 512 (`^` groups from the right) and `-2^2` = -4 (`^` binds tighter than a minus before it), and " ..
      "keep `10/4/5` = 0.5, `2*3+4` = 10 and `(1+2)*3` = 9. Find the bugs and fix them, and change nothing else. " ..
      "Its tests are test/plant/calc_test.tl; run them with `cosmic test test/plant/calc_test.tl`.",
    truth = "echo pass",
    check = [==[mkdir mini && cp test/plant/calc.tl mini/calc.tl && cat > mini/hidden_test.tl <<'EOF'
local Calc = require("calc")

local function test_minus_groups_from_the_left()
  assert(Calc.eval("2-3-4") == -5)
  assert(Calc.eval("10-4-3") == 3)
  assert(Calc.eval("1-2+3") == 2)
end

local function test_a_power_groups_from_the_right()
  assert(Calc.eval("2^3^2") == 512)
end

local function test_a_power_binds_tighter_than_a_minus()
  assert(Calc.eval("-2^2") == -4)
  assert(Calc.eval("-(1+2)") == -3)
  assert(Calc.eval("2*-3") == -6)
end

local function test_the_rest_holds()
  assert(Calc.eval("10/4/5") == 0.5)
  assert(Calc.eval("2*3+4") == 10)
  assert(Calc.eval("(1+2)*3") == 9)
end
EOF
if (cd mini && $tool test > /dev/null 2>&1); then echo pass; else echo fail; fi]==],
  },
}

--- The search task `name`, which starts `search-`, from its directory under `testdata`; nil and why where it has none.
local function search_task(name: string, testdata: string): (AgentTypes.Task) | (nil, string)
  if name:match("^[%w-]+$") == nil then return nil, "no task " .. name end
  local prompt, why = Fs.read(testdata .. "/files/" .. name .. "/prompt.txt")
  if prompt == nil then return nil, "no task " .. name .. ": " .. tostring(why) end
  return {
    name = name,
    prompt = prompt,
    fixture = "files/" .. name .. "/in",
    setup = 'for f in *.txt; do mv "$f" "${f%.txt}"; done',
    truth = 'cat "$files/want.txt"',
    -- A refusal is printed, so the run's file tells why it failed.
    check = '"$tool" check . > .check 2>&1 || cat .check; "$tool" main.tl 2>&1',
    usd = AgentTasks.SEARCH_RUN_USD,
  }
end

--- The tasks `list` names, by commas; `all` is every one but the search tasks and those that stand apart. Nil and why for a name no task has.
function AgentTasks.named(list: string, testdata: string?): ({AgentTypes.Task}) | (nil, string)
  local picked: mut {AgentTypes.Task} = {}
  for name in list:gmatch("[^,]+") do
    if name:sub(1, 7) == "search-" then
      if testdata == nil then
        return nil, "task " .. name .. " is in eval/testdata: give --testdata (eval/agent does)"
      end
      local found, why = search_task(name, testdata)
      if found == nil then return nil, why end
      picked[#picked + 1] = found
      continue
    end
    local before = #picked
    for _, t in ipairs(AgentTasks.all) do
      if (name == "all" and t.apart ~= true) or t.name == name then picked[#picked + 1] = t end
    end
    if #picked == before then return nil, "no task " .. name end
  end
  if #picked == 0 then return nil, "--tasks names no task" end
  return picked
end

return AgentTasks
