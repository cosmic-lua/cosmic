--- What `cosmic deploy` has to do: what an app says ([`cosmic.cloudflare`]) against what Cloudflare has. Nothing here asks or
--- changes anything.
---
--- Nothing is kept of an earlier deploy but what each Worker carries: a tag with its app, and on each version that a deploy made
--- the hash of its content. So Cloudflare is always asked what is there. A version that somebody else made, or an older one that
--- they went back to, has another hash or none, or is given other things.

local type Cloudflare = require("cosmic.cloudflare")

local record plan
  --- A kind of store.
  enum Kind
    "d1"
    "kv"
  end
  --- What a Worker is given, as Cloudflare says it.
  record Bound
    type: string
    name: string
    class_name?: string
    text?: string
    --- Of a D1 database, and of a KV namespace.
    database_id?: string
    namespace_id?: string
  end
  --- What the tags of a Worker say.
  record Marks
    --- The app that it is of; "" where none is told.
    app: string
    --- The tags that somebody else gave it.
    others: {string}
  end
  --- A Worker at Cloudflare.
  record There
    marks: Marks
    --- Whether it answers with files.
    files: boolean
    --- The rest is read only of the Workers that the app is about.
    bindings: {Bound}
    --- What its newest version is given, which need not be the one that runs. An upload keeps the secrets of this one.
    newest: {Bound}
    --- The hash of what runs; "" where no deploy put that there.
    content: string
    --- Whether it answers at workers.dev.
    open: boolean
  end
  --- What there is at Cloudflare.
  record Actual
    workers: {string: There}
    --- The names of the stores by id.
    stores: {Kind:{string:string}}
  end
  --- A store by its name.
  record Store
    kind: Kind
    name: string
  end
  --- What is to be done with a Worker.
  record Step
    worker: Cloudflare.Worker
    content: string
    --- Whether there is none yet.
    first: boolean
    --- What differs: nothing where it stays as it is.
    changes: {string}
    --- Whether it has to go up.
    upload: boolean
    --- Whether its address has to be opened or closed, and whether it is open then.
    address: boolean
    open: boolean
    --- The secrets whose values go with it.
    secrets: {string}
  end
  --- What makes the one agree with the other.
  record Difference
    stores: {Store}
    steps: {Step}
    --- What is there and not in the app: what it is, and what deletes it.
    left: {string}
  end

  --- The kinds of store.
  mut KINDS: {Kind}
  --- The binding and the class of durable object that worker.mjs has.
  mut PROGRAM: string
  mut CLASS: string
  --- The variable that says to worker.mjs which copies of the program there are.
  mut COPIES: string
end

plan.KINDS = { "d1", "kv" }
plan.PROGRAM = "PROGRAM"
plan.CLASS = "Program"
plan.COPIES = "COPIES"

local APP_TAG <const> = "cosmic-app="

--- What `tags` say.
function plan.marks(tags: {string}): plan.Marks
  local app = ""
  local others: mut {string} = {}
  for _, tag in ipairs(tags) do
    if tag:sub(1, #APP_TAG) == APP_TAG then
      app = tag:sub(#APP_TAG + 1)
    else
      others[#others + 1] = tag
    end
  end
  return { app = app, others = others }
end

--- The tags of a Worker of `app`, which had `others`. One that a line put there with no file is of no app: "".
function plan.tags(app: string, others: {string}): {string}
  local out: mut {string} = {}
  if app ~= "" then out[1] = APP_TAG .. app end
  for _, tag in ipairs(others) do
    out[#out + 1] = tag
  end
  return out
end

--- The keys of `map` in order.
local function sorted(map: {string:string}): {string}
  local names: mut {string} = {}
  for name in pairs(map) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- The stores of a kind that `worker` has, by variable.
function plan.stores_of(worker: Cloudflare.Worker, kind: plan.Kind): {string:string}
  return (if kind == "d1" then worker.d1 else worker.kv end) or {}
end

--- Whether a program of `cosmic deploy` is there.
function plan.runs(there: plan.There): boolean
  for _, bound in ipairs(there.bindings) do
    if bound.type == "durable_object_namespace" and bound.name == plan.PROGRAM and bound.class_name == plan.CLASS then
      return true
    end
  end
  return false
end

--- Why `worker` of `app` may not take the place of what has its name, or nil.
local function taken(app: string, worker: Cloudflare.Worker, there: plan.There): string?
  local ran = plan.runs(there)
  -- One with a program and no tag is of a line that named that program: the first app that has it takes it over.
  if (there.marks.app == "" and not ran) or (there.marks.app ~= "" and there.marks.app ~= app) then
    if there.marks.app ~= "" then
      return "the Worker " .. worker.name .. " is of the app " .. there.marks.app .. ": deploy it from there, or give this one another name"
    end
    return "the account has a Worker " .. worker.name .. " that `cosmic deploy` did not make: give this one another name"
  end
  if ran and worker.files ~= nil then
    return worker.name .. " is a program there, whose files would be lost: give the Worker with files another name"
  end
  if worker.program ~= nil and there.files then
    return worker.name .. " has files there and no program: give the program another name"
  end
  return nil
end

--- What a binding gives, so that two of them can be told apart. `stores` has the names of stores by id.
local function gives(bound: plan.Bound, stores: {plan.Kind:{string:string}}): string
  if bound.type == "d1" then return "d1 " .. (stores["d1"]![bound.database_id or ""] or "") end
  if bound.type == "kv_namespace" then
    return "kv " .. (stores["kv"]![bound.namespace_id or ""] or "")
  end
  return bound.type .. " " .. (bound.text or bound.class_name or "")
end

--- What `worker` is to be given, but for its secrets, each as `gives` says it.
local function wanted(worker: Cloudflare.Worker): {string:string}
  if worker.program == nil then return {} end
  local out: mut {string:string} = { [plan.PROGRAM] = "durable_object_namespace " .. plan.CLASS, [plan.COPIES] = "plain_text " .. (worker.copies or "one") }
  for name, value in pairs(worker.variables or {}) do
    out[name] = "plain_text " .. value
  end
  for _, kind in ipairs(plan.KINDS) do
    for name, store in pairs(plan.stores_of(worker, kind)) do
      out[name] = kind .. " " .. store
    end
  end
  return out
end

--- What is to be done with `worker`, whose content has the hash `content`. `anew` has the secrets to replace.
local function step_of(app: string, worker: Cloudflare.Worker, there: plan.There?, stores: {plan.Kind:{string:string}}, content: string, anew: {string:boolean}): plan.Step
  local secrets: mut {string} = {}
  if there == nil then
    for _, name in ipairs(worker.secrets or {}) do
      secrets[#secrets + 1] = name
    end
    return { worker = worker, content = content, first = true, changes = { "new" }, upload = true, address = true, open = worker.workers_dev ~= false, secrets = secrets }
  end
  local changes: mut {string} = {}
  if there.marks.app ~= app then changes[1] = "of the app " .. app .. " from now on" end
  if there.content ~= content then changes[#changes + 1] = "its content" end
  local has: mut {string:string} = {}
  local secret: mut {string:boolean} = {}
  for _, bound in ipairs(there.newest) do
    if bound.type == "secret_text" then secret[bound.name] = true end
  end
  for _, bound in ipairs(there.bindings) do
    if bound.type ~= "secret_text" then has[bound.name] = gives(bound, stores) end
  end
  local wants = wanted(worker)
  for _, name in ipairs(sorted(wants)) do
    if has[name] ~= wants[name] then
      changes[#changes + 1] = if name == plan.COPIES then "copies = " .. (worker.copies or "one") elseif secret[name] == true then
        name .. " in place of the secret" else name end
    end
  end
  for _, name in ipairs(sorted(has)) do
    if wants[name] == nil then changes[#changes + 1] = "no more " .. name end
  end
  for _, name in ipairs(worker.secrets or {}) do
    if secret[name] ~= true or anew[name] == true then
      secrets[#secrets + 1] = name
      changes[#changes + 1] = "the secret " .. name
    end
  end
  local upload = #changes > 0
  -- A line that names a program does not say if its address is open: whoever closed it keeps it closed.
  local open = if app == "" then there.open else worker.workers_dev ~= false end
  if there.open ~= open then
    changes[#changes + 1] = "its address on workers.dev, " .. (if open then "open" else "closed" end)
  end
  return { worker = worker, content = content, first = false, changes = changes, upload = upload, address = there.open ~= open, open = open, secrets = secrets }
end

--- Why `app` cannot be put there, or nil.
function plan.refusal(app: Cloudflare.App, actual: plan.Actual): string?
  for _, worker in ipairs(app.workers) do
    local there = actual.workers[worker.name]
    if there ~= nil then
      local why = taken(app.name, worker, there)
      if why ~= nil then return why end
    end
  end
  return nil
end

--- What makes `actual` agree with `app`. `contents` has the hash of each Worker's content, and `anew` the secrets to replace.
function plan.of(app: Cloudflare.App, actual: plan.Actual, contents: {string:string}, anew: {string:boolean}): plan.Difference
  local steps: mut {plan.Step} = {}
  local stores: mut {plan.Store} = {}
  local left: mut {string} = {}
  local named: mut {string: Cloudflare.Worker} = {}
  local used: mut {string:boolean} = {}
  for _, worker in ipairs(app.workers) do
    named[worker.name] = worker
    steps[#steps + 1] = step_of(app.name, worker, actual.workers[worker.name], actual.stores, contents[worker.name] or "", anew)
  end
  for _, kind in ipairs(plan.KINDS) do
    local there: mut {string:boolean} = {}
    for _, name in pairs(actual.stores[kind]!) do
      there[name] = true
    end
    for _, worker in ipairs(app.workers) do
      local of = plan.stores_of(worker, kind)
      for _, variable in ipairs(sorted(of)) do
        local name = of[variable]!
        used[kind .. "/" .. name] = true
        if there[name] ~= true then
          there[name] = true
          stores[#stores + 1] = { kind = kind, name = name }
        end
      end
    end
  end

  local workers: mut {string} = {}
  -- A line that names a program does not say what else there should be.
  if app.name ~= "" then
    for name in pairs(actual.workers) do
      workers[#workers + 1] = name
    end
  end
  table.sort(workers)
  local function leave(what: string)
    if used[what] == true then return end
    used[what] = true
    -- Somebody else gives a store any name, and this is for a shell.
    if what:find("[%c']") ~= nil then
      left[#left + 1] = (what:gsub("%c", "?")) .. ": Cloudflare's dashboard deletes it"
      return
    end
    local word = if what:find("^[%w/_-]+$") ~= nil then what else "'" .. what .. "'" end
    left[#left + 1] = what .. ": `cosmic deploy --delete " .. word .. "` deletes it, with all that it holds"
  end
  for _, name in ipairs(workers) do
    local there, worker = actual.workers[name]!, named[name]
    if worker ~= nil or there.marks.app == app.name then
      if worker == nil then leave("worker/" .. name) end
      local declared: mut {string:boolean} = {}
      if worker ~= nil then
        for variable in pairs(wanted(worker)) do
          declared[variable] = true
        end
        for _, secret in ipairs(worker.secrets or {}) do
          declared[secret] = true
        end
      end
      for _, bound in ipairs(there.newest) do
        local kind: plan.Kind? = if bound.type == "d1" then "d1" elseif bound.type == "kv_namespace" then "kv" else nil end
        if kind ~= nil then
          local store = actual.stores[kind]![bound.database_id or bound.namespace_id or ""]
          if store ~= nil then leave(kind .. "/" .. store) end
        elseif worker ~= nil and bound.type == "secret_text" and declared[bound.name] ~= true then
          left[#left + 1] = "the secret " .. bound.name .. " of " .. name .. ", which the Worker keeps: Cloudflare's dashboard deletes it"
        end
      end
    end
  end
  return { stores = stores, steps = steps, left = left }
end

--- What `made` says to a person, a line for each thing.
function plan.lines(made: plan.Difference): {string}
  local out: mut {string} = {}
  for _, store in ipairs(made.stores) do
    out[#out + 1] = "+ " .. store.kind .. "/" .. store.name .. ": new"
  end
  for _, step in ipairs(made.steps) do
    out[#out + 1] = (if step.first then "+" elseif #step.changes > 0 then "~" else "=" end) .. " worker/" .. step.worker.name .. ": " ..
      (if #step.changes > 0 then table.concat(step.changes, ", ") else "as it is" end)
  end
  for _, one in ipairs(made.left) do
    out[#out + 1] = "? " .. one
  end
  return out
end

return plan
