--- The message text of the few errno failures a program using cosmic's
--- filesystem calls is likely to meet, each with what to check when it
--- happens. A failing [`cosmic.sys`] call returns `nil, message, errno`,
--- and a wrapper such as [`cosmic.fs`] returns a [`cosmic.failure`] that holds
--- the path and that message, written `path: No such file or directory`
--- by `tostring`. The message is the same on every
--- OS ([`sys.errno_message`] returns it). `cosmic docs ENOENT`, or any
--- field below, finds this page, and an uncaught error that ends with one
--- of the messages is followed by what its field says ([`Errors.guidance`]).
local record Errno
  --- the path does not exist -- check it is spelled right, and that
  --- every parent directory already exists; cosmic.fs creates no
  --- parent directories on its own
  ENOENT: string
  --- the process does not have permission for this path -- check its
  --- ownership and mode, cosmic.fs.stat's own fields
  EACCES: string
  --- something is already at this path -- cosmic.fs.remove it first,
  --- or use a call that tolerates an existing target
  EEXIST: string
  --- a path segment that should be a directory is a plain file
  --- instead -- check every component up to the last
  ENOTDIR: string
  --- the path names a directory where a file was expected -- reading
  --- or writing needs a file path, not a directory
  EISDIR: string
  --- the filesystem holding this path is full
  ENOSPC: string
  --- this process already has too many files open -- close ones no
  --- longer needed before opening more
  EMFILE: string
end

-- Each field's own value is the exact message text it stands for, not
-- a description of it: what an uncaught error's message ends with, and
-- what [`Errors.guidance`] finds the field's comment by.
local errno: Errno = {
  ENOENT = "No such file or directory",
  EACCES = "Permission denied",
  EEXIST = "File exists",
  ENOTDIR = "Not a directory",
  EISDIR = "Is a directory",
  ENOSPC = "No space left on device",
  EMFILE = "No file descriptors available",
}

return errno
