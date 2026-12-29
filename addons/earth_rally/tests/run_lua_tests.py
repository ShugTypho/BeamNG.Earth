#!/usr/bin/env python3
"""Run BeamNG.Earth Rally Lua test suites via lupa (Lua 5.1 / LuaJIT-compatible)."""
import sys
from lupa import lua51

DEFAULT_SUITES = [
    'addons/earth_rally/tests/test_driver.lua',
    'addons/earth_rally/tests/test_overtake.lua',
    'addons/earth_rally/tests/test_pacenotes.lua',
    'addons/earth_rally/tests/test_partime.lua',
    'addons/earth_rally/tests/test_rally.lua',
    'addons/earth_rally/tests/test_scores.lua',
    'addons/earth_rally/tests/test_startzone.lua',
]


def run_suite(path):
    lua = lua51.LuaRuntime()
    lua.execute(f"arg = {{ [0] = {path!r} }}; _exit_code = 0; os.exit = function(c) _exit_code = c or 0 end")
    lua.execute(open(path, encoding='utf-8').read())
    return int(lua.globals()._exit_code or 0)


def main():
    suites = sys.argv[1:] or DEFAULT_SUITES
    rc = 0
    for path in suites:
        print(f'=== {path} ===', flush=True)
        code = run_suite(path)
        if code != 0:
            rc = 1
    sys.exit(rc)


if __name__ == '__main__':
    main()
