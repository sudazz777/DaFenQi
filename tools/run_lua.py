import ctypes
import sys

lib = ctypes.CDLL(sys.argv[2])
lib.luaL_newstate.restype = ctypes.c_void_p
lib.luaL_openlibs.argtypes = [ctypes.c_void_p]
lib.luaL_loadfile.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
lib.lua_pcall.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]
lib.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
lib.lua_tolstring.restype = ctypes.c_char_p
lib.lua_close.argtypes = [ctypes.c_void_p]
state = lib.luaL_newstate()
lib.luaL_openlibs(state)
code = lib.luaL_loadfile(state, sys.argv[1].encode())
if code == 0:
    code = lib.lua_pcall(state, 0, -1, 0)
if code:
    print(lib.lua_tolstring(state, -1, None).decode(), file=sys.stderr)
else:
    print('PASS: ' + sys.argv[1])
lib.lua_close(state)
sys.exit(bool(code))
