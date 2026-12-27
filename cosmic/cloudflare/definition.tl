--- What an application at Cloudflare is ([`cosmic.cloudflare`], which gives these types), and which one cannot be there.

local Failure = require("cosmic.failure")

local record definition
  --- Which copies of a program run.
  enum Copies
    --- One for the whole world, which keeps its files in /data.
    "one"
    --- One for each place where people come in at Cloudflare, as near as it hosts them. None keeps a file.
    "near"
  end

  --- How the address of a page is read: `html_handling` of Cloudflare's static assets.
  enum HtmlHandling
    "auto-trailing-slash"
    "force-trailing-slash"
    "drop-trailing-slash"
    "none"
  end

  --- What answers where there is no file: `not_found_handling` of Cloudflare's static assets.
  enum NotFoundHandling
    "none"
    "404-page"
    "single-page-application"
  end

  --- A Worker: a program, or files. It has `program` or `files`, and the other fields of that kind.
  record Worker
    --- Its name at Cloudflare, and in its address: `https://<name>.<subdomain>.workers.dev`.
    name: string

    --- The directory of a web server of the project, as `cmd/api`, which is built for wasm.
    program?: string
    --- Which copies of it run: `one` when nil.
    copies?: Copies
    --- The variables of the program whose values are secret. The value is not here: a deploy takes it from the
    --- environment where the Worker lacks it, and where `--secret` asks for a new one.
    secrets?: {string}
    --- The variables of the program whose values anyone may read who sees the program that deploys it.
    variables?: {string:string}
    --- The D1 databases of the program: the variable that [`cosmic.cloudflare.d1`] opens, and the database's name.
    d1?: {string:string}
    --- The KV namespaces of the program: the variable that [`cosmic.cloudflare.kv`] opens, and the namespace's name.
    kv?: {string:string}

    --- The directory of files that the Worker answers with. Its files `_headers` and `_redirects` are rules of Cloudflare's.
    --- A link in it, or a name that begins with a dot, but `.well-known`, stops the deploy.
    files?: string
    --- `auto-trailing-slash` when nil.
    html_handling?: HtmlHandling
    --- `none` when nil.
    not_found_handling?: NotFoundHandling

    --- Whether anybody reaches it at its address on workers.dev: yes when nil. With `false`, only a route or a domain that
    --- Cloudflare has for it leads there.
    workers_dev?: boolean
  end

  --- What a project has at Cloudflare.
  record App
    --- What tells its Workers from those of other projects in the account. Keep it: another name is another app, which may not
    --- touch the Workers of this one.
    name: string
    --- In the order in which they are put there.
    workers: {Worker}
  end
end

--- The variables that the Worker's own scripts give a program.
local TAKEN <const>: {string:boolean} = { PROGRAM = true, COPIES = true, HOME = true, PWD = true, CLOUDFLARE_STORES_KEY = true }

--- Whether `name` may be that of a Worker, which is a part of a host name.
local function hostly(name: string): boolean
  return #name <= 63 and name:find("^[a-z0-9][a-z0-9-]*$") ~= nil and name:sub(-1) ~= "-"
end

--- Whether `name` may be that of a database or a namespace: Cloudflare takes more, but a line names it too.
local function plain(name: string): boolean
  return #name <= 64 and name:find("^[%w_][%w_-]*$") ~= nil
end

--- Why `worker` is no Worker, or nil.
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

--- `made` where it can be put at Cloudflare, or nil and why not.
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
