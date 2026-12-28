--- Types for a Cloudflare application (re-exported by [`cosmic.cloudflare`]) and validation of its definition.

local Failure = require("cosmic.failure")

local record definition
  --- Which copies of a program run.
  enum Copies
    --- One for the whole world, which keeps its files in /data.
    "one"
    --- One copy per Cloudflare location near incoming requests. None keeps files.
    "near"
  end

  --- How the address of a page is read: `html_handling` of Cloudflare's static assets.
  enum HtmlHandling
    "auto-trailing-slash"
    "force-trailing-slash"
    "drop-trailing-slash"
    "none"
  end

  --- How requests for missing files are handled: `not_found_handling` of Cloudflare's static assets.
  enum NotFoundHandling
    "none"
    "404-page"
    "single-page-application"
  end

  --- A Worker: either a program or files. Set `program` or `files` and the other fields for that kind.
  record Worker
    --- Its name at Cloudflare, and in its address: `https://<name>.<subdomain>.workers.dev`.
    name: string

    --- Directory of a project web server to build for wasm, such as `cmd/api`.
    program?: string
    --- Which copies of it run: `one` when nil.
    copies?: Copies
    --- Secret environment variable names for the program. Values are not stored here: a deploy reads them from the
    --- environment when the Worker lacks a secret or when `--secret` updates it.
    secrets?: {string}
    --- Non-secret environment variables for the program. Anyone who can read the deploy program can read their
    --- values.
    variables?: {string:string}
    --- D1 databases for the program, mapping the environment variable name that [`cosmic.cloudflare.d1`] opens to the
    --- database name.
    d1?: {string:string}
    --- KV namespaces for the program, mapping the environment variable name that [`cosmic.cloudflare.kv`] opens to
    --- the namespace name.
    kv?: {string:string}

    --- Directory of static files that the Worker serves. `_headers` and `_redirects` are Cloudflare rules. Any
    --- symlink or dot-prefixed name other than `.well-known` stops the deploy.
    files?: string
    --- `auto-trailing-slash` when nil.
    html_handling?: HtmlHandling
    --- `none` when nil.
    not_found_handling?: NotFoundHandling

    --- Whether the Worker is reachable on workers.dev (true when nil). When `false`, only a configured Cloudflare
    --- route or domain reaches it.
    workers_dev?: boolean
  end

  --- What a project has at Cloudflare.
  record App
    --- App name that distinguishes this project's Workers from others in the account. Do not change it: a different
    --- name creates a separate app that cannot touch these Workers.
    name: string
    --- Workers to deploy, in deployment order.
    workers: {Worker}
  end
end

--- The variables that the Worker's own scripts give a program.
local TAKEN <const>: {string:boolean} = { PROGRAM = true, COPIES = true, HOME = true, PWD = true, CLOUDFLARE_STORES_KEY = true }

--- Returns whether `name` is valid for a Worker (a valid hostname label).
local function hostly(name: string): boolean
  return #name <= 63 and name:find("^[a-z0-9][a-z0-9-]*$") ~= nil and name:sub(-1) ~= "-"
end

--- Returns whether `name` is valid for a database or namespace. Cloudflare allows more characters, but the command
--- line also names them.
local function plain(name: string): boolean
  return #name <= 64 and name:find("^[%w_][%w_-]*$") ~= nil
end

--- Returns an error message if `worker` is invalid, or nil.
local function wrong(worker: definition.Worker): string?
  if not hostly(worker.name) then
    return "its name has at most 63 lower-case letters, digits and hyphens, with no hyphen at an end"
  end
  if (worker.program == nil) == (worker.files == nil) then
    return "it must have either `program` or `files`"
  end
  if worker.files ~= nil then
    if worker.copies ~= nil or worker.secrets ~= nil or worker.variables ~= nil or worker.d1 ~= nil or worker.kv ~= nil then
      return "it has `files`, which cannot be used with `copies`, `secrets`, `variables`, `d1` or `kv`"
    end
    return nil
  end
  if worker.html_handling ~= nil or worker.not_found_handling ~= nil then
    return "it has a `program`, which cannot be used with `html_handling` or `not_found_handling`"
  end
  local given: mut {string:boolean} = {}
  local function astray(name: string): string?
    if name:find("^[%a_][%w_]*$") == nil then return name .. " is not a valid variable name" end
    if TAKEN[name] == true then return "the Worker itself provides the variable " .. name end
    if given[name] == true then return "two things have the variable " .. name end
    given[name] = true
    return nil
  end
  for _, name in ipairs(worker.secrets or {}) do
    local why = astray(name)
    if why ~= nil then return why end
  end
  for name in pairs(worker.variables or {}) do
    local why = astray(name)
    if why ~= nil then return why end
  end
  for _, stores in ipairs({ worker.d1 or {}, worker.kv or {} }) do
    for name, store in pairs(stores) do
      local why = astray(name)
      if why ~= nil then return why end
      if not plain(store) then
        return name .. ": a store name has at most 64 letters, digits, _ and hyphens"
      end
    end
  end
  return nil
end

--- Validates `made` for Cloudflare and returns it, or nil and a failure.
function definition.check(made: definition.App): (definition.App) | (nil, Failure)
  if not hostly(made.name) then
    return nil, Failure.new("cloudflare: the app's name has at most 63 lower-case letters, digits and hyphens, with no hyphen at an end")
  end
  local named: mut {string:boolean} = {}
  for _, worker in ipairs(made.workers) do
    local why = wrong(worker) or (if named[worker.name] == true then "two Workers have this name" else nil end)
    if why ~= nil then
      return nil, Failure.new("cloudflare: the Worker " .. worker.name .. ": " .. why)
    end
    named[worker.name] = true
  end
  return made
end

return definition
