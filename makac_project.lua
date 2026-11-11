-- Project wiring for nvme-check.
--
-- This file is tracked even though `.makac/*` is otherwise gitignored: it is
-- the hand-written project file and lives BESIDE the data directory. It is the
-- project's dependency manifest -- think requirements.txt or package.json --
-- and `makac fetch` resolves it. Do not point it at a local checkout unless
-- you are developing the package itself.
--
-- Input keys are local labels. makac.qemu comes from Git, pinned to a
-- revision; this repo's own harness package is used in place.
return {
	inputs = {
		qemu = {
			fetcher = "fetchgit",
			with = {
				url = "https://github.com/jwdevantier/makac.qemu",
				-- first revision providing qemu:img's out.key, which
				-- testlib/lib/arch.lua requires to key cached VM state
				rev = "a22ea0adb0e2cf4e22669a85c3f718ddee792567",
			},
		},
		nvmecheck = {
			fetcher = "filesystem",
			with = { path = "testlib" },
		},
	},
	-- aliases are what workflows and packages use: 'qemu:img' in a step's
	-- uses field, require("pkgs/qemu/...") in Lua
	packages = { qemu = "qemu", nvmecheck = "nvmecheck" },
}
