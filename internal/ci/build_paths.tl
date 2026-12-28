--- Uses the candidate's resolver on the driver that is already running,
--- before boot has produced any candidate executable or database.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Hash = require("cosmic.hash")
local Launch = require("internal.ci.launch")
local Proc = require("cosmic.proc")
local Project = require("cosmic.project")

local record BuildPaths
  --- How to start the running driver: its command line, environment and descriptors.
  record Driver
    argv: {string}
    env: {string:string}
    fds: {integer:integer | string}
  end
end

local directories: mut {string:string} = {}

--- Returns the command line, environment and descriptors to start the running driver with `words` appended, bypassing
--- its launcher if it has one (`values` are added to the launcher's environment). The driver's program
--- (internal/ci/launch.tl) has no launcher to bypass: the command starts the cosmic binary that [`Launch.cosmic`]
--- returns. `words` must never begin with `--standalone`. Running a file standalone via the driver's own path does
--- not check bin/cosmic-bootstrap's path, so the two callers that need it ([`BuildPaths.directory`], and
--- check-islands, which type-checks what the list names) append it themselves.
function BuildPaths.driver(words: {string}, values: {string:string}): BuildPaths.Driver
  assert(words[1] ~= "--standalone", "BuildPaths.driver does not run a file standalone; see its comment")
  local cosmic = Launch.cosmic()
  if cosmic ~= nil then
    -- The driver's program relaunches itself, not cosmic.
    return { argv = { cosmic, table.unpack(words) }, env = values, fds = {} }
  end
  local argv, env, fds = Proc.relaunch_command(words, values, nil, false)
  if argv == nil then error(tostring(env)) end
  return { argv = argv, env = assert(env), fds = fds }
end

--- Returns the build directory that the running driver uses for the project at `root`, from which `cosmic test` reads
--- placed files. This is the directory named by its cosmic.project (and also returned by its internal.build.paths).
function BuildPaths.driven(root: string): string
  local location, trouble = Project.directory(root)
  assert(location, "build directory: " .. tostring(trouble))
  assert(location.none == "", "build directory: " .. location.none)
  return location.directory
end

--- Returns the generated directory for `root` under `environment`. `source` names the checkout whose resolver applies
--- when `root` is an application project that does not contain the build system itself.
function BuildPaths.directory(root: string, environment?: {string:string}, source?: string): string
  local values = environment or Env.all()
  local resolver = (source or root) .. "/internal/build/paths.tl"
  local parts = { resolver, root }
  for _, name in ipairs({ "COSMIC_BUILD_HOME", "XDG_CACHE_HOME", "HOME" }) do
    parts[#parts + 1] = name .. "=" .. (values[name] or "")
  end
  local key = Hash.hex_sha256(table.concat(parts, "\0"))
  local known = directories[key]
  if known ~= nil then return known end
  -- The resolver is internal/build/paths.tl in a checkout, which internal/ci/bootstrap-files.txt lists (enforced by
  -- check-islands). This is the only standalone run via the driver's own path in this module.
  local driver = BuildPaths.driver({}, values)
  local argv: mut {string} = {}
  for _, word in ipairs(driver.argv) do
    argv[#argv + 1] = word
  end
  for _, word in ipairs({ "--standalone", resolver, root }) do
    argv[#argv + 1] = word
  end
  local answer, why = Child.run(argv,
    { env = driver.env, fds = driver.fds, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  assert(answer, why)
  assert(answer.ok, "build directory: " .. (answer.stderr or "") ..
      " (status " .. tostring(Child.shell_status(answer)) .. ")")
  local directory = assert((answer.stdout or ""):match("^([^\n]+)\n$"),
    "build directory resolver did not print one path")
  assert(directory:sub(1, 1) == "/", "build directory is not absolute: " .. directory)
  directories[key] = directory
  return directory
end

return BuildPaths
