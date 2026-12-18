"""Run test_plugin.lua under lupa with KOReader stubs. Exit 1 on any failure."""
import os
import pathlib
import sys
import shutil
import tempfile

if "--luajit" in sys.argv:
    from lupa.luajit21 import LuaRuntime
else:
    from lupa import LuaRuntime

here = pathlib.Path(__file__).resolve().parent
plugin_dir = (here.parent / "agentcompanion.koplugin").resolve()

# The proxy test rewrites config.lua. Keep it and cache writes in a fixture.
with tempfile.TemporaryDirectory() as root:
    fixture = pathlib.Path(root) / "plugins" / plugin_dir.name
    shutil.copytree(plugin_dir / "icons", fixture / "icons")
    (fixture / "config.lua").write_text("return { base_url = 'http://localhost:8765/fixture', fallback_urls = {'http://localhost:8766/fixture'} }\n", encoding="utf-8")
    (pathlib.Path(root) / "settings" / "agentcompanion").mkdir(parents=True)

    lua = LuaRuntime()
    lua.execute("os.execute = function() return true end")
    if os.name == "nt":
        # Kindle uses POSIX rename, which replaces an existing destination.
        def rename(src, dst):
            try:
                os.replace(src, dst)
                return True
            except OSError:
                return None

        lua.globals().os.rename = rename
    lua.globals().__PLUGIN_PATH = str(plugin_dir / "main.lua")
    lua.globals().__PLUGIN_DIR = str(fixture)
    lua.execute((here / "test_plugin.lua").read_text(encoding="utf-8"))
print(lua.globals()._RESULTS)
failures = int(lua.globals()._FAILURES)
print(f"lua plugin tests: failures={failures}")
sys.exit(1 if failures else 0)
