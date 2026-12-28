--- The message text of the few errno failures a program using cosmic's filesystem calls is likely to meet, each with
--- what to check when it happens. A failing [`cosmic.sys`] call returns `nil, message, errno`. A wrapper such as
--- [`cosmic.fs`] returns a [`cosmic.failure`] that holds the path and that message, written
--- `path: No such file or directory` by `tostring`. The message is the same on every OS ([`sys.errno_message`]
--- returns it). `cosmic docs ENOENT`, or any field below, finds this page. When an uncaught error ends with one of
--- these messages, [`Errors.guidance`] shows what its field says.
local record Errno
  --- The path does not exist. Check that it is spelled right and that every parent directory already exists.
  --- cosmic.fs creates no parent directories on its own.
  ENOENT: string
  --- The process does not have permission for this path. Check its ownership and mode (the fields of cosmic.fs.stat).
  EACCES: string
  --- Something is already at this path. Remove it first with cosmic.fs.remove, or use a call that tolerates an
  --- existing target.
  EEXIST: string
  --- A path segment expected to be a directory is a plain file instead. Check every component up to the last.
  ENOTDIR: string
  --- The path names a directory where a file was expected. Reading or writing needs a file path, not a directory.
  EISDIR: string
  --- The filesystem holding this path is full.
  ENOSPC: string
  --- This process already has too many files open. Close unused files before opening more.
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
