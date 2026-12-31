--- The commands that act on files and text, by name. Each group is loaded when one of its commands first runs.

local Commands = require("internal.shell.command")

local record Applets
  --- Every command's name, with what loads its group.
  table: {string: function(): Commands.Applets}
end

--- Each group's names.
local GROUPS <const>: {{load: function(): Commands.Applets, names: string}} = {
  { load = function(): Commands.Applets return require("internal.shell.commands_text") end,
    names = "cat head tail wc cut tr sort uniq grep egrep fgrep tee seq paste comm join nl fold expand unexpand base64 base32 strings column tac rev shuf yes" },
  { load = function(): Commands.Applets return require("internal.shell.commands_files") end,
    names = "ls cp mv rm mkdir rmdir touch ln chmod chown chgrp stat mktemp basename dirname realpath readlink truncate install du tree mkfifo unlink" },
  { load = function(): Commands.Applets return require("internal.shell.commands_find") end, names = "find" },
  { load = function(): Commands.Applets return require("internal.shell.commands_sed") end, names = "sed" },
  { load = function(): Commands.Applets return require("internal.shell.commands_awk") end, names = "awk" },
  { load = function(): Commands.Applets return require("internal.shell.commands_data") end, names = "md5sum sha1sum sha256sum sha384sum sha512sum sha3sum cksum od hexdump hd xxd cmp diff patch dd split file" },
  { load = function(): Commands.Applets return require("internal.shell.commands_archive") end, names = "tar gzip gunzip zcat bzip2 bunzip2 bzcat xz unxz xzcat zstd unzstd zstdcat zip unzip" },
  { load = function(): Commands.Applets return require("internal.shell.commands_page") end, names = "less more wget" },
  { load = function(): Commands.Applets return require("internal.shell.commands_os") end, names = "os" },
  { load = function(): Commands.Applets return require("internal.shell.commands_system") end,
    names = "env printenv sleep usleep date cal expr xargs timeout watch nohup sh uname arch hostname whoami id groups nproc tty ps uptime free sync clear reset" },
}

local TABLE: mut {string: function(): Commands.Applets} = {}
for _, group in ipairs(GROUPS) do
  for name in group.names:gmatch("%S+") do
    TABLE[name] = group.load
  end
end

Applets.table = TABLE

--- The command `name`, or nil where there is none.
function Applets.find(name: string): Commands.Applet?
  local loads = TABLE[name]
  if loads == nil then return nil end
  return loads()[name]
end

return Applets
