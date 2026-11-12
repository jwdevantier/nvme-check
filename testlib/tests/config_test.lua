#!/usr/bin/env makac
-- Explicit-config regression test: packages are loaded before this script runs,
-- just as they are for nvme-check.lua. The arch descriptor must therefore
-- resolve its QEMU binary only after config.set_path(), and every package must
-- share the canonical config module.

local config = require("pkgs/nvmecheck/config")
local arch = require("pkgs/nvmecheck/arch")

local path = os.tmpname()
local marker = "/explicit/config/selection/qemu-system-x86_64"
makac.fs.write_file(path, ([=[
return { qemu = { amd64 = { bin = %q } } }
]=]):format(marker))

config.set_path(path)
assert(config.path() == path, "explicit path was not retained")
assert(config.source() == "flag -c/--config", "explicit source was not reported")
assert(arch.get("amd64").qemu_bin == marker,
	"arch used a QEMU binary cached before the explicit config was selected")

os.remove(path)
print("explicit config selection after package loading: PASS")
