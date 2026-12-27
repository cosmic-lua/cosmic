--- Internal: how code that hands a descriptor to C or to a program learns that it is a file of a [`cosmic.volume`], without
--- requiring that module. [`./internal/cosmic/volume_calls.tl`] sets this while a volume is mounted.

local record Mounts
  --- Whether `fd` is a file of a volume, which only the functions of [`cosmic.sys`] can read or write.
  mut holds?: function(fd: integer): boolean
end

return Mounts
