--- Volumes that the programs which a test starts have too.

local Poll = require("cosmic.poll")
local type Volume = require("cosmic.volume")
local volume_server = require("internal.cosmic.volume_server")

local record volume_fixture
end

--- Runs `does` in a task of [`Poll.run`] while this program serves `volumes`, so that what it starts has them.
function volume_fixture.serving(volumes: {Volume.Open}, does: function())
  Poll.run(function()
    local servers: mut {volume_server.Served} = {}
    for i, volume in ipairs(volumes) do
      servers[i] = assert(volume_server.serve(volume.files))
    end
    does()
    for _, server in ipairs(servers) do
      server:close()
    end
  end)
end

return volume_fixture
