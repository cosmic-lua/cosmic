--- Computes a deploy plan by comparing an app definition ([`cosmic.cloudflare`]) against the current state on
--- Cloudflare. This module performs no network requests or changes.
---
--- No local state is kept between deploys. Each Worker carries its app name in a tag, and each deployed version
--- carries its content hash. Because of this, every deploy queries Cloudflare for the live state. A version deployed
--- externally or rolled back has a different hash, no hash, or different bindings.

local type Cloudflare = require("cosmic.cloudflare.definition")

local record plan
  --- A kind of store.
  enum Kind
    "d1"
    "kv"
  end
  --- A Worker binding as reported by Cloudflare.
  record Bound
    type: string
    name: string
    class_name?: string
    text?: string
    --- ID of a D1 database or a KV namespace.
    database_id?: string
    namespace_id?: string
  end
  --- Parsed tags of a Worker.
  record Marks
    --- The owning app name, or "" if untagged.
    app: string
    --- Tags not managed by cosmic.
    others: {string}
  end
  --- A Worker at Cloudflare.
  record There
    marks: Marks
    --- Whether the Worker serves static files.
    files: boolean
    --- The remaining fields are populated only for Workers named in the app.
    bindings: {Bound}
    --- Bindings of the newest version, which may differ from the active version. Uploads inherit secrets from this
    --- version.
    newest: {Bound}
    --- Content hash of the running version, or "" if not set by a deploy.
    content: string
    --- Whether the Worker is enabled on workers.dev.
    open: boolean
    --- Whether preview URLs for older versions are enabled on workers.dev. Apps never request this.
    previews: boolean
  end
  --- Current state on Cloudflare.
  record Actual
    workers: {string: There}
    --- Store names indexed by kind and ID.
    stores: {Kind:{string:string}}
  end
  --- A store by its name.
  record Store
    kind: Kind
    name: string
  end
  --- Planned actions for a single Worker.
  record Step
    worker: Cloudflare.Worker
    content: string
    --- Whether the Worker does not exist yet.
    first: boolean
    --- Descriptions of what changed, or empty if unchanged.
    changes: {string}
    --- Whether the Worker needs to be uploaded.
    upload: boolean
    --- Whether the workers.dev address needs to change, and its target enabled state.
    address: boolean
    open: boolean
    --- Secret names whose values are included in the upload.
    secrets: {string}
  end
  --- The changes needed to match Cloudflare with the app.
  record Difference
    stores: {Store}
    steps: {Step}
    --- Resources on Cloudflare not in the app, with instructions to delete each.
    left: {string}
  end

  --- The kinds of store.
  mut KINDS: {Kind}
  --- Binding name and Durable Object class name used by worker.mjs.
  mut PROGRAM: string
  mut CLASS: string
  --- Environment variable name telling worker.mjs which copies of the program run: `one` or `near`.
  mut COPIES: string
end

plan.KINDS = { "d1", "kv" }
plan.PROGRAM = "PROGRAM"
plan.CLASS = "Program"
plan.COPIES = "COPIES"

local APP_TAG <const> = "cosmic-app="

--- Parses `tags` into an app name and remaining tags.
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

--- Returns the tag list for a Worker belonging to `app`, preserving `others`.
function plan.tags(app: string, others: {string}): {string}
  local out: mut {string} = { APP_TAG .. app }
  for _, tag in ipairs(others) do
    out[#out + 1] = tag
  end
  return out
end

--- Returns the keys of `map` in sorted order.
local function sorted(map: {string:string}): {string}
  local names: mut {string} = {}
  for name in pairs(map) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- Returns the `kind` stores configured on `worker`, keyed by variable name.
function plan.stores_of(worker: Cloudflare.Worker, kind: plan.Kind): {string:string}
  return (if kind == "d1" then worker.d1 else worker.kv end) or {}
end

--- Returns true if `there` runs a cosmic program.
local function runs(there: plan.There): boolean
  for _, bound in ipairs(there.bindings) do
    if bound.type == "durable_object_namespace" and bound.name == plan.PROGRAM and bound.class_name == plan.CLASS then
      return true
    end
  end
  return false
end

--- Returns an error message if `worker` of `app` cannot replace `there`, or nil if it can.
local function taken(app: string, worker: Cloudflare.Worker, there: plan.There): string?
  local ran = runs(there)
  -- An untagged Worker running a cosmic program is adopted by the first app that includes it.
  if (there.marks.app == "" and not ran) or (there.marks.app ~= "" and there.marks.app ~= app) then
    if there.marks.app ~= "" then
      return "the Worker " .. worker.name .. " belongs to the app " .. there.marks.app .. ": deploy it from there, or give this one another name"
    end
    return "the account has a Worker " .. worker.name .. " that no cosmic app created: give this one another name"
  end
  if ran and worker.files ~= nil then
    return worker.name .. " is a program there, whose files would be lost: give the Worker with files another name"
  end
  if worker.program ~= nil and there.files then
    return worker.name .. " has files there and no program: give the program another name"
  end
  return nil
end

--- Returns a comparable string for `bound`, resolving store IDs via `stores`.
local function gives(bound: plan.Bound, stores: {plan.Kind:{string:string}}): string
  if bound.type == "d1" then return "d1 " .. (stores["d1"]![bound.database_id or ""] or "") end
  if bound.type == "kv_namespace" then
    return "kv " .. (stores["kv"]![bound.namespace_id or ""] or "")
  end
  return bound.type .. " " .. (bound.text or bound.class_name or "")
end

--- Returns the expected non-secret bindings for `worker`, formatted like `gives`.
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

--- Builds the plan step for `worker` with content hash `content`. `anew` lists secrets to replace.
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
  local open = worker.workers_dev ~= false
  if there.open ~= open then
    changes[#changes + 1] = "its address on workers.dev, " .. (if open then "open" else "closed" end)
  end
  if there.previews then changes[#changes + 1] = "no address for each version" end
  return { worker = worker, content = content, first = false, changes = changes, upload = upload, address = there.open ~= open or there.previews, open = open, secrets = secrets }
end

--- Returns an error message if `app` conflicts with `actual`, or nil if deployment can proceed.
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

--- Computes the changes needed to sync `actual` with `app`. `contents` maps each Worker name to its content hash, and
--- `anew` lists secrets to replace.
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
  for name in pairs(actual.workers) do
    workers[#workers + 1] = name
  end
  table.sort(workers)
  local function leave(what: string)
    if used[what] == true then return end
    used[what] = true
    -- External store names can contain arbitrary characters, and this line is for a shell. Quote the name, or give no
    -- command when quotes cannot hold it.
    if what:find("[%c']") ~= nil then
      left[#left + 1] = (what:gsub("%c", "?")) .. ": delete it in Cloudflare's dashboard"
      return
    end
    local word = if what:find("^[%w/_-]+$") ~= nil then what else "'" .. what .. "'" end
    left[#left + 1] = what .. ": `--delete " .. word .. "` deletes it and all its data"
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
          left[#left + 1] = "the secret " .. bound.name .. " of " .. name .. ", kept by the Worker: delete it in Cloudflare's dashboard"
        end
      end
    end
  end
  return { stores = stores, steps = steps, left = left }
end

--- Formats `made` as human-readable lines, one per resource.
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
