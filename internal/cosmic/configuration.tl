--- The files of a person's own settings for cosmic.

local record configuration
end

--- Returns the path of the file `name` in cosmic's configuration directory: `$XDG_CONFIG_HOME/cosmic`, or `~/.config/cosmic`.
--- Returns nil if `env` has neither an absolute `XDG_CONFIG_HOME` nor an absolute `HOME`.
function configuration.path(env: function(string): string?, name: string): string?
  local base = env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) ~= "/" then
    local home = env("HOME") or ""
    if home:sub(1, 1) ~= "/" then return nil end
    base = home .. "/.config"
  end
  return base .. "/cosmic/" .. name
end

return configuration
