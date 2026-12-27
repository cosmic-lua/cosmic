--- The token of the sign-in to GitHub that a tab keeps, made anew before it ends.
--- @tree

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local type GithubDevice = require("cosmic.github_device")
local type Home = require("cmd.cosmic.tabos.home")
local Poll = require("cosmic.poll")

--- What the store calls the sign-in.
local NAME <const> = "secret.github"

--- The sign-in in `keys`.
local class Kept
  keys: Home.Keys
  --- The right to renew it.
  renewing: Poll.Lock
  --- A token that lasts a while yet and could not be renewed, and until when it is not tried again, by the monotonic clock.
  mut spare: string
  --- The sign-in that it is of.
  mut spare_of: string
  mut again_ns: integer

  --- The token to use now: a new one where it ends soon, which is kept first, as what makes the next is in it. `opts` say how GitHub is asked.
  function now(self, opts: GithubDevice.Options): (string) | (nil, Failure)
    -- Opened when one is used: what it brings is not to hold up a start.
    local GithubSignIn = require("cosmic.agent.github_sign_in")
    local lasting = GithubSignIn.lasting(self.keys:kept(NAME))
    if lasting ~= nil then return lasting end
    -- What makes a new one serves once, and a push asks for many things at a time.
    local turn, cancelled = self.renewing:acquire()
    if turn == nil then return nil, cancelled end
    local _ <close> = Defer.new(function() self.renewing:release() end)
    local before = self.keys:kept(NAME)
    if self.spare ~= "" and before == self.spare_of and Clock.monotonic_ns() < self.again_ns then
      return self.spare
    end
    local got, why = GithubSignIn.fresh(before, opts)
    if got == nil then
      return nil, Failure.new(why.message .. ": try again, or sign in again with `cosmic agent key github`")
    end
    -- A clone asks for thousands of things, and each would wait for another try.
    self.spare, self.spare_of = if got.kept == before then got.token else "" end, before
    self.again_ns = Clock.monotonic_ns() + Clock.minutes(1)
    -- Where the person signed out or in meanwhile, theirs stays.
    if got.kept ~= before and self.keys:kept(NAME) == before then
      local ok, unkept = self.keys:write(NAME, got.kept)
      if ok == nil then
        return nil, Failure.new(unkept.message .. ": the new sign-in to GitHub is lost; sign in again with `cosmic agent key github`")
      end
    end
    return got.token
  end
end

local record GithubToken
  type Kept = Kept
end

--- The sign-in that `keys` hold.
function GithubToken.new(keys: Home.Keys): Kept
  return { keys = keys, renewing = Poll.lock("the sign-in to GitHub is being renewed"), spare = "", spare_of = "", again_ns = 0 }
end

return GithubToken
