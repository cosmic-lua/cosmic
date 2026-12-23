-- What an errno is called and what it says, from core/errnos.c's table: the two functions of [`cosmic.sys`] that make no
-- system call, for a module that makes none.
--- @kind binding

local record errnos
  -- What [`sys.errno_name`] returns for `number`.
  name: function(number: integer): string?
  -- What [`sys.errno_message`] returns for `number`.
  message: function(number: integer): string
end

return errnos
