import ctypes, sys
libc = ctypes.CDLL(None, use_errno=True)
pid = int(sys.argv[1])
for name, n in (("procargs2", 49), ("procargs", 38)):
    mib = (ctypes.c_int * 3)(1, n, pid)
    size = ctypes.c_size_t(262144)
    buf = ctypes.create_string_buffer(262144)
    r = libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0)
    print(name, "rc", r, "errno", ctypes.get_errno(), "secret", b"S4SECRETARG" in buf.raw[:size.value])
