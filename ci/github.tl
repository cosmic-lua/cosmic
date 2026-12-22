--- What the driver's lookups of GitHub (ceilings_base.tl, prerelease.tl)
--- ask of the world, as one record a test replaces: the API's responses,
--- the clock, a wait, and the places a step's words go. The live one asks
--- the API through [`GithubApi`], whose token comes from GH_TOKEN or
--- GITHUB_TOKEN in the environment and goes to the API's origin alone.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local StepEnv = require("ci.step_env")
local GithubApi = require("ci.github_api")
local Json = require("cosmic.json")
local Clock = require("cosmic.clock")

local record Github
  --- What a lookup asks of the world. A call that fails returns nil or
  --- false, and why (a lookup never fails its step); none of these raises.
  record Host
    --- The pages of GET `path`, each as the API's JSON text: one
    --- where `paginate` is false, every page where it is true. A call
    --- that takes longer than `seconds` fails.
    fetch: Fetch
    --- DELETE `path`.
    delete: Delete
    --- The time, in seconds since the epoch.
    now: function(): integer
    --- Waits `seconds`.
    sleep: function(seconds: integer)
    --- A line of the step's outputs ($GITHUB_OUTPUT), `name=value`.
    output: function(line: string)
    --- A line on the step's standard output.
    print: function(line: string)
    --- A line of the job's summary ($GITHUB_STEP_SUMMARY), if it has one.
    summary: function(line: string)
  end
  type Fetch = function(path: string, paginate: boolean, seconds: integer): {string}?, string
  type Delete = function(path: string, seconds: integer): boolean, string
  --- [`Host`]'s `fetch` and `delete`, over `client`: a GET whose JSON is
  --- checked to be an object, a listing's pages following the `Link`
  --- header's next URL, and a DELETE.
  record Over
    fetch: Fetch
    delete: Delete
  end
  over: function(client: GithubApi.Client): Over
  --- The host that asks the API in `env`, the process's environment. A
  --- lookup fails, saying why, where `env` holds no token. `test` is
  --- [`GithubApi.live`]'s.
  live: function(env: {string:string}, test?: GithubApi.Live): Host
  --- Whether `text` is a whole commit id.
  is_commit: function(text: string): boolean
  --- `host`'s `print` and `summary` of `line`.
  say: function(host: Host, line: string)
  --- `host.fetch`, with the reason a failed lookup gives printed, so a
  --- step's log says why it asked again.
  ask: function(host: Host, path: string, paginate: boolean, seconds: integer): {string}?
  --- `driver.tl github-reach`: 0 where GitHub's API answers one of `host`'s
  --- three requests with success, else 1. ci.yml runs it on a pull request
  --- that runs the product's parts, one that moves the driver's pin among them.
  reach: function(host: Host): integer
  reach_command: function(argv: {string}): integer
end

function Github.is_commit(text: string): boolean
  return #text == 40 and text:match("^[0-9a-f]+$") ~= nil
end

function Github.ask(host: Github.Host, path: string, paginate: boolean, seconds: integer): {string}?
  local pages, why = host.fetch(path, paginate, seconds)
  if pages == nil then host.print("lookup failed: " .. why) end
  return pages
end

function Github.say(host: Github.Host, line: string)
  host.print(line)
  host.summary(line)
end

function Github.over(client: GithubApi.Client): Github.Over
  local function fetch(path: string, paginate: boolean, seconds: integer): {string}?, string
    if paginate then return GithubApi.pages(client, path, seconds) end
    local text, why = GithubApi.get(client, path, seconds)
    if text == nil then return nil, why end
    local page, trouble = Json.decode_object(text)
    if page == nil then return nil, "GET " .. path .. ": " .. tostring(trouble) end
    return { text }, ""
  end
  local function delete(path: string, seconds: integer): boolean, string
    return GithubApi.delete(client, path, seconds)
  end
  return { fetch = fetch, delete = delete }
end

function Github.live(env: {string:string}, test?: GithubApi.Live): Github.Host
  local client, absent = GithubApi.live(env, test)
  local over: Github.Over
  if client ~= nil then
    over = Github.over(client)
  else
    over = {
      fetch = function(_path: string, _paginate: boolean, _seconds: integer): {string}?, string
        return nil, absent
      end,
      delete = function(_path: string, _seconds: integer): boolean, string
        return false, absent
      end,
    }
  end
  local function line(fd: integer, text: string)
    local _, _ = Fs.put(fd, text .. "\n")
  end
  return {
    fetch = over.fetch,
    delete = over.delete,
    now = function(): integer return Clock.now_ns() // 1000000000 end,
    sleep = function(seconds: integer)
      local _, _ = Clock.sleep(Clock.seconds(seconds))
    end,
    -- Standard output for a run by hand.
    output = function(text: string)
      local _, _ = StepEnv.output(env, text .. "\n", function(unset: string)
        local _, _ = Fs.put(Fs.stdout, unset)
      end)
    end,
    print = function(text: string) line(Fs.stdout, text) end,
    summary = function(text: string)
      local _, _ = StepEnv.summary(env, text .. "\n")
    end,
  }
end

function Github.reach(host: Github.Host): integer
  for try = 1, 3 do
    if try > 1 then host.sleep(10) end
    if Github.ask(host, "rate_limit", false, 30) ~= nil then
      host.print("github-reach: GitHub's API answers the pinned driver")
      return 0
    end
  end
  host.print("github-reach: none of the pinned driver's 3 requests of GitHub's API succeeded")
  return 1
end

function Github.reach_command(_argv: {string}): integer
  return Github.reach(Github.live(Env.all()))
end

return Github
