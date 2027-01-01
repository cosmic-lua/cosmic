--- Internal: the policy of a program as the host of a page or an app reads it (core/wasm/host.mjs, [`Policy`]), from a policy of
--- [`cosmic.sandbox`] ([`./cosmic/sandbox/page.tl`]) or from the mounts of a new root ([`./internal/cosmic/reach.tl`]). What starts any
--- program can load this.

local record Policy
  record Path
    --- A real path.
    path: string
    letters: string
  end
  record Plan
    paths: mut {Path}
    caps: {Path}
    calls: {string}
    connect: {string}
    --- What a program under a new root has mounted from other programs, and then all that it can connect to: a URL, a line end
    --- and the directory of the server's files.
    mounts?: {string}
  end
end

--- Returns `plan` as JSON, or nil and the reason. It is written here rather than with [`cosmic.json`] so edits to that module do
--- not affect everything that starts a child. Refuses non-UTF-8 text because the host would read a different path.
function Policy.text(plan: Policy.Plan): (string) | (nil, string)
  local function quoted(text: string): string
    return '"' .. (text:gsub('[%c"\\]', function(c: string): string
      return ("\\u%04x"):format(c:byte()!)
    end)) .. '"'
  end
  local function paths(all: {Policy.Path}): string
    local out: mut {string} = {}
    for _, one in ipairs(all) do
      out[#out + 1] = '{"letters":' .. quoted(one.letters) .. ',"path":' .. quoted(one.path) .. "}"
    end
    return "[" .. table.concat(out, ",") .. "]"
  end
  local function words(all: {string}): string
    local out: mut {string} = {}
    for _, one in ipairs(all) do
      out[#out + 1] = quoted(one)
    end
    return "[" .. table.concat(out, ",") .. "]"
  end
  local text = '{"calls":' .. words(plan.calls) .. ',"caps":' .. paths(plan.caps) .. ',"connect":' .. words(plan.connect) ..
    (if plan.mounts ~= nil then ',"mounts":' .. words(plan.mounts!) else "" end) .. ',"paths":' .. paths(plan.paths) .. "}"
  if utf8.len(text) == nil then
    return nil, "a path or host in the policy is not valid UTF-8, which a web page requires"
  end
  return text
end

return Policy
