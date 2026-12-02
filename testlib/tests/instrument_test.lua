#!/usr/bin/env makac
-- SPDX-FileCopyrightText: 2026 Jesper Wendel Devantier
-- SPDX-License-Identifier: BSD-2-Clause
--
-- testlib/tests/instrument_test.lua
--
-- Unit tests for instrumentation mode (testlib/lib/instrument.lua):
-- capability specs, sanitizer-report scanning, the artifacts-root marker
-- protocol, stale `.gcda` clearing, and the probe/refusal path.
-- Pure Lua only — no VMs, no QEMU, no instrumented build required.
--
--   makac run testlib/tests/instrument_test.lua

local instrument = require("pkgs/nvmecheck/instrument")
local instrument_report = require("pkgs/nvmecheck/instrument_report")

local total, failed = 0, 0

local function report(ok, label, detail)
	total = total + 1
	if not ok then
		failed = failed + 1
		print(("FAIL %s%s"):format(label, detail and ("\n     " .. detail) or ""))
	end
end

---@param s string|nil
---@return string
local function show(s)
	return ("%q"):format(tostring(s))
end

---@param path string
local function rmrf(path)
	local parent, name = path:match("^(.*)/[^/]+$"), path:match("([^/]+)$")
	if parent and name then pcall(function() makac.fs.open_dir(parent):remove(name) end) end
end

---@param cmd string
---@return boolean
local function have(cmd)
	local ok, res = pcall(makac.exec, { "sh", "-c", "command -v " .. cmd .. " >/dev/null 2>&1" })
	return ok and res.code == 0
end

-- --- parse() ------------------------------------------------------------------

do
	local spec = instrument.parse("asan,ubsan")
	report(spec.asan == true and spec.ubsan == true and spec.gcov == nil,
		"parse: asan,ubsan", ("got %s"):format(show(spec.asan) .. " " .. show(spec.ubsan)))

	local gcov = instrument.parse("gcov")
	report(gcov.gcov == true and gcov.asan == nil, "parse: gcov",
		("got gcov=%s asan=%s"):format(show(gcov.gcov), show(gcov.asan)))

	local spaced = instrument.parse("  asan , ubsan ,gcov ")
	report(spaced.asan and spaced.ubsan and spaced.gcov,
		"parse: whitespace around tokens", "tokens not trimmed")

	report(instrument.parse("asan,asan").asan == true, "parse: duplicate token",
		"a repeated token did not parse")
end

---@param build fun()
---@return string|nil
local function err_of(build)
	local ok, err = pcall(build)
	if ok then return nil end
	return tostring(err)
end

---@param label string
---@param build fun()
---@param needles string[]
local function expect_err(label, build, needles)
	local msg = err_of(build)
	if msg == nil then
		report(false, label, "no error raised")
		return
	end
	local missing = {}
	for _, needle in ipairs(needles) do
		if not msg:find(needle, 1, true) then missing[#missing + 1] = needle end
	end
	report(#missing == 0, label,
		("message %s lacks %s"):format(show(msg), table.concat(missing, ", ")))
end

expect_err("parse: unknown token", function() instrument.parse("asan,tsan") end,
	{ "tsan", "asan", "ubsan", "gcov" })
expect_err("parse: empty spec", function() instrument.parse("") end,
	{ "empty capability spec" })
expect_err("parse: whitespace spec", function() instrument.parse("   ") end,
	{ "empty capability spec" })
expect_err("parse: nil spec", function() instrument.parse(nil) end,
	{ "empty capability spec" })

-- --- scan() -------------------------------------------------------------------

-- A realistic ASan report: trigger line, stack, allocation note, SUMMARY.
local ASAN_REPORT = table.concat({
	"==4242==ERROR: AddressSanitizer: heap-use-after-free on address 0x602000000010 at pc 0x55d0a1b2c3d4 bp 0x7ffd00000000 sp 0x7ffd00000000",
	"READ of size 4 at 0x602000000010 thread T0",
	"    #0 0x55d0a1b2c3d4 in nvme_rw hw/nvme/ctrl.c:1234:9",
	"    #1 0x55d0a1b2e000 in nvme_process_db hw/nvme/ctrl.c:2345:5",
	"    #2 0x55d0a1b2f000 in main /build/qemu/system/main.c:123:1",
	"",
	"0x602000000010 is located 0 bytes inside of 4-byte region [0x602000000010,0x602000000014)",
	"allocated by thread T0 here:",
	"    #0 0x7f0000000000 in malloc (/lib/libasan.so+0x12345)",
	"SUMMARY: AddressSanitizer: heap-use-after-free hw/nvme/ctrl.c:1234:9 in nvme_rw",
	"",
	"qemu-system-x86_64: terminating on signal 6",
}, "\n")

do
	local findings = instrument.scan(ASAN_REPORT)
	report(#findings == 1, "scan: one finding per ASan report",
		("got %d findings"):format(#findings))
	local f = findings[1] or {}
	report(f.tool == "asan", "scan: asan tool", ("got %s"):format(show(f.tool)))
	report(f.first_line ~= nil and f.first_line:find("ERROR: AddressSanitizer", 1, true) ~= nil,
		"scan: first_line is the trigger line", ("got %s"):format(show(f.first_line)))
	report(f.excerpt ~= nil and f.excerpt:find("SUMMARY: AddressSanitizer", 1, true) ~= nil,
		"scan: excerpt reaches the SUMMARY", "SUMMARY missing from excerpt")
	report(f.excerpt ~= nil and f.excerpt:find("hw/nvme/ctrl.c:1234:9", 1, true) ~= nil,
		"scan: excerpt keeps the stack verbatim", "stack frame missing from excerpt")
	report(f.excerpt ~= nil and not f.excerpt:find("terminating on signal", 1, true),
		"scan: excerpt stops at the report end", "unrelated QEMU output swallowed")
	report(f.lines == 10, "scan: line count", ("got %s"):format(show(f.lines)))
end

do
	local findings = instrument.scan(
		"/build/qemu/hw/nvme/ctrl.c:99:12: runtime error: signed integer overflow: " ..
		"2147483647 + 1 cannot be represented in type 'int'\n" ..
		"    #0 0x55d0a1b2c3d4 in nvme_rw /build/qemu/hw/nvme/ctrl.c:99:12\n" ..
		"    #1 0x55d0a1b2e000 in main /build/qemu/system/main.c:1:1\n" ..
		"QEMU emulator version 11.1.90\n")
	report(#findings == 1, "scan: one ubsan finding", ("got %d"):format(#findings))
	local f = findings[1] or {}
	report(f.tool == "ubsan", "scan: ubsan tool", ("got %s"):format(show(f.tool)))
	report(f.first_line ~= nil and f.first_line:find("runtime error:", 1, true) ~= nil,
		"scan: ubsan first_line", ("got %s"):format(show(f.first_line)))
	report(f.lines == 3, "scan: ubsan keeps the stack only", ("got %s"):format(show(f.lines)))
end

do
	local findings = instrument.scan(
		"==777==ERROR: LeakSanitizer: detected memory leaks\n\n" ..
		"Direct leak of 48 byte(s) in 1 object(s) allocated from:\n" ..
		"    #0 0x7f0000000000 in malloc (/lib/libasan.so+0x12345)\n\n" ..
		"SUMMARY: AddressSanitizer: 48 byte(s) leaked in 1 allocation(s).\n")
	report(#findings == 1, "scan: one leak finding per report", ("got %d"):format(#findings))
	local f = findings[1] or {}
	report(f.tool == "leak", "scan: leak tool", ("got %s"):format(show(f.tool)))
	report(f.excerpt ~= nil and f.excerpt:find("Direct leak of 48 byte(s)", 1, true) ~= nil,
		"scan: leak excerpt keeps the detail", "leak detail missing from excerpt")
	report(f.excerpt ~= nil and f.excerpt:find("byte(s) leaked", 1, true) ~= nil,
		"scan: leak excerpt reaches the summary", "summary missing from excerpt")
	report(f.lines == 6, "scan: leak line count", ("got %s"):format(show(f.lines)))
end

do
	local findings = instrument.scan(
		"==1==WARNING: ASan doesn't fully support makecontext/swapcontext functions " ..
		"and may produce false positives in some cases!\n" ..
		"QEMU emulator version 11.1.90 (v11.1.0-3837-g36df5915b4d-dirty)\n" ..
		"qemu-system-x86_64: -device nvme: warning: something\n")
	report(#findings == 0, "scan: clean text has no findings",
		("got %d findings"):format(#findings))
end

do
	local findings = instrument.scan(
		"boot: starting\n" ..
		"==9==ERROR: AddressSanitizer: SEGV on unknown address 0x000000000000\n" ..
		"    #0 0x55d0a1b2c3d4 in nvme_rw hw/nvme/ctrl.c:7:1\n" ..
		"SUMMARY: AddressSanitizer: SEGV hw/nvme/ctrl.c:7:1 in nvme_rw\n" ..
		"/build/qemu/hw/nvme/io.c:42:3: runtime error: shift exponent 64 is too large for 64-bit type 'long long unsigned int'\n" ..
		"    #0 0x55d0a1b2e000 in nvme_io /build/qemu/hw/nvme/io.c:42:3\n" ..
		"guest exit: 0\n")
	report(#findings == 2, "scan: asan and ubsan are two findings",
		("got %d findings"):format(#findings))
	report(findings[1] and findings[1].tool == "asan", "scan: both in order (asan first)",
		("got %s"):format(show(findings[1] and findings[1].tool)))
	report(findings[2] and findings[2].tool == "ubsan", "scan: both in order (ubsan second)",
		("got %s"):format(show(findings[2] and findings[2].tool)))
end

do
	report(#instrument.scan(nil) == 0, "scan: nil text", "nil text produced findings")
	report(#instrument.scan("") == 0, "scan: empty text", "empty text produced findings")
end

-- --- prepare_artifacts() ------------------------------------------------------

do
	local root = tostring(makac.fs.mktemp_dir("nvmecheck-instrument-test"))

	-- (a) an existing directory without the marker is never adopted
	local unmarked = tostring(makac.fs.path_join(root, "unmarked"))
	makac.fs.mkdir_p(unmarked)
	makac.fs.write_file(tostring(makac.fs.path_join(unmarked, "keep.txt")), "x\n")
	expect_err("prepare_artifacts: unmarked dir refused",
		function() instrument.prepare_artifacts(unmarked) end,
		{ "refusing", instrument.MARKER, unmarked })
	report(makac.fs.stat(tostring(makac.fs.path_join(unmarked, "keep.txt"))) ~= nil,
		"prepare_artifacts: refusal leaves the directory alone", "file was deleted")

	-- (b) a marked root is wiped, recursively, and re-marked
	local marked = tostring(makac.fs.path_join(root, "marked"))
	makac.fs.mkdir_p(marked)
	makac.fs.write_file(tostring(makac.fs.path_join(marked, instrument.MARKER)), "marker\n")
	makac.fs.write_file(tostring(makac.fs.path_join(marked, "leftover.log")), "old\n")
	makac.fs.mkdir_p(tostring(makac.fs.path_join(marked, "cases/deep")))
	makac.fs.write_file(tostring(makac.fs.path_join(marked, "cases/deep/old.log")), "old\n")
	local prepared = instrument.prepare_artifacts(marked)
	report(prepared == marked or prepared:find(marked, 1, true) == 1,
		"prepare_artifacts: returns the artifacts path", ("got %s"):format(show(prepared)))
	report(makac.fs.stat(tostring(makac.fs.path_join(marked, instrument.MARKER))) ~= nil,
		"prepare_artifacts: marker recreated", "marker missing after wipe")
	local left = {}
	for _, entry in ipairs(makac.fs.listdir(marked) or {}) do left[#left + 1] = entry.name end
	report(#left == 1 and left[1] == instrument.MARKER,
		"prepare_artifacts: contents wiped recursively",
		("still present: %s"):format(table.concat(left, ", ")))
	for _, name in ipairs({ "leftover.log", "cases", "cases/deep/old.log" }) do
		report(makac.fs.stat(tostring(makac.fs.path_join(marked, name))) == nil,
			"prepare_artifacts: removed " .. name, "still exists")
	end

	-- (c) a missing path is created, marker included
	local fresh = tostring(makac.fs.path_join(root, "fresh/nested"))
	local created = instrument.prepare_artifacts(fresh)
	report(makac.fs.stat(created) ~= nil, "prepare_artifacts: missing path created",
		("nothing at %s"):format(show(created)))
	local marker = tostring(makac.fs.path_join(created, instrument.MARKER))
	report(makac.fs.stat(marker) ~= nil, "prepare_artifacts: marker written",
		("nothing at %s"):format(show(marker)))

	-- (d) a plain file where a directory is expected is refused
	local plain = tostring(makac.fs.path_join(root, "plain-file"))
	makac.fs.write_file(plain, "x\n")
	expect_err("prepare_artifacts: file refused",
		function() instrument.prepare_artifacts(plain) end,
		{ "not a directory", plain })

	rmrf(root)
	report(makac.fs.stat(root) == nil, "prepare_artifacts: temp dir cleaned up",
		("still at %s"):format(show(root)))
end

-- --- clean_gcda() -------------------------------------------------------------

do
	local root = tostring(makac.fs.mktemp_dir("nvmecheck-gcda-test"))
	local function touch(rel)
		local p = tostring(makac.fs.path_join(root, rel))
		local parent = p:match("^(.*)/[^/]+$")
		if parent then makac.fs.mkdir_p(parent) end
		makac.fs.write_file(p, "counters\n")
		return p
	end
	local a = touch("libsystem.a.p/hw_nvme_ctrl.c.gcda")
	local b = touch("libmigration.a.p/deep/nested.c.gcda")
	local keep = touch("libsystem.a.p/hw_nvme_ctrl.c.gcno")

	local removed = instrument.clean_gcda(root)
	report(removed == 2, "clean_gcda: counts removed files", ("got %d"):format(removed))
	report(makac.fs.stat(a) == nil and makac.fs.stat(b) == nil,
		"clean_gcda: gcda files are gone", "a .gcda survived")
	report(makac.fs.stat(keep) ~= nil, "clean_gcda: keeps .gcno", ".gcno was deleted")
	report(instrument.clean_gcda(root) == 0, "clean_gcda: idempotent",
		"second run removed files")

	rmrf(root)
end

-- --- coverage() / coverage_text() -------------------------------------------
--
-- The gcovr run itself needs a real `-Db_coverage=true` build dir; these cover
-- the failure modes (which must be values, never errors) and the one-line form
-- the runner prints.

do
	local root = tostring(makac.fs.mktemp_dir("nvmecheck-coverage-test"))
	local artifacts = instrument.prepare_artifacts(
		tostring(makac.fs.path_join(root, "artifacts")))
	instrument.begin_run({
		artifacts_abs = artifacts,
		spec = "gcov",
		selection = { "nvme14m:inspect[arch=amd64,dev=nvme]" },
	})

	-- no gcov-probed binary took part: actionable, not a crash and not 0 %
	local cov = instrument.coverage()
	report(type(cov) == "table" and cov.err ~= nil,
		"coverage: no gcov binary is an error value", "coverage returned no error")
	report((cov.err or ""):find("gcov-instrumented", 1, true) ~= nil,
		"coverage: error says a gcov binary is needed", ("got %s"):format(show(cov.err)))
	report(instrument.state().coverage == cov, "coverage: result recorded in the run",
		"state().coverage was not updated")

	-- a gcov probe whose build dir has no source tree next to it: refused with
	-- the heuristic named, instead of running gcovr with the wrong --root
	local build_dir = tostring(makac.fs.path_join(root, "build-gcov"))
	makac.fs.mkdir_p(build_dir)
	instrument.qemu_record("amd64", {
		path = tostring(makac.fs.path_join(build_dir, "qemu-system-x86_64")),
		sha256 = ("0"):rep(64),
		symbols = { asan = false, ubsan = false, gcov = true },
		build_dir = build_dir,
	})
	cov = instrument.coverage()
	report((cov.err or ""):find("source tree", 1, true) ~= nil,
		"coverage: missing source root refused", ("got %s"):format(show(cov.err)))
	report(cov.build_dir == build_dir, "coverage: failure names the build dir",
		("got %s"):format(show(cov.build_dir)))
	local failed_text = instrument.coverage_text(cov)
	report(failed_text:sub(1, 7) == "failed:",
		"coverage_text: failure form", ("got %s"):format(show(failed_text)))

	local summary = {
		totals = {
			line = { covered = 1, total = 2, pct = 50 },
			["function"] = { covered = 0, total = 0, pct = nil },
			branch = { covered = 1, total = 4, pct = 25 },
		},
	}
	report(instrument.coverage_text(summary)
			== "line 50.0 % (1/2), function n/a, branch 25.0 % (1/4)",
		"coverage_text: one line, one decimal, n/a metric",
		("got %s"):format(show(instrument.coverage_text(summary))))

	-- a new run forgets the previous coverage result
	instrument.begin_run({ artifacts_abs = artifacts, spec = "gcov",
		selection = { "nvme14m:inspect[arch=amd64,dev=nvme]" } })
	report(instrument.state().coverage == nil, "coverage: begin_run resets it",
		"a previous coverage result leaked into the new run")

	rmrf(root)
end

local missing_bin = "/nonexistent/nvme-check/instrument/qemu-system-x86_64"
expect_err("probe: nonexistent path refused",
	function() instrument.probe(missing_bin) end,
	{ missing_bin })

do
	-- A fake "QEMU" (a shell script) has no sanitizer symbols: probing it must
	-- succeed, and requesting a capability it lacks must be a refusal that
	-- names both the binary and the capability. Skipped if no symbol tool
	-- exists at all (probe's documented failure mode).
	if have("strings") or have("nm") or have("readelf") then
		local root = tostring(makac.fs.mktemp_dir("nvmecheck-probe-test"))
		local fake = tostring(makac.fs.path_join(root, "qemu-system-x86_64"))
		makac.fs.write_file(fake,
			"#!/bin/sh\n[ \"$1\" = --version ] && echo 'QEMU emulator version 0.0.0 (fake)'\nexit 0\n")
		makac.exec({ "chmod", "0755", fake })

		local probe = instrument.probe(fake)
		report(probe.path ~= nil and probe.path:find("qemu-system-x86_64", 1, true) ~= nil,
			"probe: path recorded", ("got %s"):format(show(probe.path)))
		report(probe.version == "0.0.0 (fake)", "probe: version parsed",
			("got %s"):format(show(probe.version)))
		report(type(probe.sha256) == "string" and #probe.sha256 == 64,
			"probe: sha256 recorded", ("got %s"):format(show(probe.sha256)))
		report(probe.symbols.asan == false and probe.symbols.ubsan == false
			and probe.symbols.gcov == false,
			"probe: no capabilities in a plain binary", "symbols reported present")
		report(probe.build_dir == root, "probe: build dir is the binary's directory",
			("got %s"):format(show(probe.build_dir)))
		report(instrument.probe(fake) == probe, "probe: cached per canonical path",
			"a second probe returned a different table")
		report(instrument.capabilities_text(probe) == "asan=no ubsan=no gcov=no",
			"capabilities_text: plain binary",
			("got %s"):format(show(instrument.capabilities_text(probe))))

		local artifacts = instrument.prepare_artifacts(
			tostring(makac.fs.path_join(root, "artifacts")))
		instrument.begin_run({
			artifacts_abs = artifacts,
			spec = "asan,ubsan",
			where_expr = "arch=amd64",
			selectors = { "nvme14m" },
			selection = { "nvme14m:inspect[arch=amd64,dev=nvme]" },
		})
		report(instrument.enabled(), "begin_run: enabled", "still disabled")
		report(instrument.requested() ~= nil and instrument.requested().asan == true,
			"begin_run: requested spec", "spec not stored")
		local selection = makac.fs.read_file(
			tostring(makac.fs.path_join(artifacts, "selection.txt"))) or ""
		report(selection:find("^where: arch=amd64\n") ~= nil,
			"begin_run: selection.txt where line", ("got %s"):format(show(selection)))
		report(selection:find("\nselectors: nvme14m\n", 1, true) ~= nil,
			"begin_run: selection.txt selectors line", ("got %s"):format(show(selection)))
		report(selection:find("\nnvme14m:inspect[arch=amd64,dev=nvme]\n", 1, true) ~= nil,
			"begin_run: selection.txt case line", ("got %s"):format(show(selection)))

		expect_err("require_capabilities: missing capability refused",
			function() instrument.require_capabilities(fake, "amd64") end,
			{ "asan", "ubsan", fake })

		-- recording tolerates a case without QEMU output and writes its log
		local entry = instrument.record({
			label = "inspect[arch=amd64,dev=nvme]",
			status = "timeout",
			qemu_text = nil,
			guest_stderr = "timeout -k 5 120 : program timed out\n",
		})
		report(entry.log ~= nil and makac.fs.stat(entry.log) ~= nil,
			"record: log written without QEMU output", ("log path %s"):format(show(entry.log)))
		local log = makac.fs.read_file(entry.log) or ""
		report(log:find("status: timeout", 1, true) ~= nil
			and log:find("(no QEMU output captured)", 1, true) ~= nil,
			"record: log header and empty-output marker",
			("got %s"):format(show(log)))
		report(log:find("## guest stderr", 1, true) ~= nil,
			"record: guest stderr preserved", "guest stderr missing from log")

		expect_err("record: unknown status refused",
			function() instrument.record({ label = "x", status = "exploded" }) end,
			{ "unknown status", "exploded" })

		local with_finding = instrument.record({
			label = "inspect[arch=amd64,dev=vnvme]",
			status = "fail",
			qemu_text = ASAN_REPORT,
		})
		report(#with_finding.findings == 1, "record: findings scanned from qemu_text",
			("got %d"):format(#with_finding.findings))
		report(#instrument.state().findings == 1, "record: findings accumulate in state",
			("got %d"):format(#instrument.state().findings))
		report(#instrument.state().cases == 2, "record: cases accumulate in state",
			("got %d"):format(#instrument.state().cases))
		report(with_finding.log:find("inspect_arch_amd64_dev_vnvme", 1, true) ~= nil,
			"record: log name is sanitised", ("got %s"):format(show(with_finding.log)))

		local qemu = instrument.state().qemu
		report(qemu.amd64 == nil, "state: a refused binary is not recorded",
			"the missing-capability binary was recorded")

		rmrf(root)
	end
end

-- --- leak_warning() ---------------------------------------------------------

do
	report(instrument.leak_warning({ asan = true }, {}) ~= nil,
		"leak_warning: unset ASAN_OPTIONS warns", "no warning")
	local msg = instrument.leak_warning({ ubsan = true }, {}) or ""
	report(msg:find("detect_leaks=0", 1, true) ~= nil,
		"leak_warning: recommends detect_leaks=0", ("got %s"):format(show(msg)))
	report(instrument.leak_warning({ asan = true },
		{ ASAN_OPTIONS = "detect_leaks=0" }) == nil,
		"leak_warning: detect_leaks=0 is quiet", "warned anyway")
	report(instrument.leak_warning({ asan = true },
		{ ASAN_OPTIONS = "detect_leaks=0:verbosity=1" }) == nil,
		"leak_warning: detect_leaks=0 anywhere in the value", "warned anyway")
	report(instrument.leak_warning({ asan = true },
		{ ASAN_OPTIONS = "abort_on_error=1" }) ~= nil,
		"leak_warning: other options still warn", "no warning")
	report(instrument.leak_warning({ gcov = true }, {}) == nil,
		"leak_warning: gcov-only runs are quiet", "warned for gcov")
	report(instrument.leak_warning(nil, {}) == nil,
		"leak_warning: no spec is quiet", "warned without a spec")
end

-- --- instrument_report.render()/write() ------------------------------------

do
	local ASAN_EXCERPT = table.concat({
		"==4242==ERROR: AddressSanitizer: heap-use-after-free on address 0x60 at pc 0x55",
		"READ of size 4 at 0x60 thread T0",
		"    #0 0x55 in nvme_rw hw/nvme/ctrl.c:1:1",
		"SUMMARY: AddressSanitizer: heap-use-after-free hw/nvme/ctrl.c:1:1 in nvme_rw",
	}, "\n")
	local LEAK_EXCERPT = "SUMMARY: AddressSanitizer: 48 byte(s) leaked in 1 allocation(s)."
	local OPTS = {
		timestamp = "2026-01-02T03:04:05Z",
		revision = { commit = "deadbeef", dirty = true },
	}

	local function synthetic_run(build_dir, log_dir)
		local case_a = "nvme14m:inspect[arch=amd64,dev=nvme]"
		local case_b = "nvme14m:features[arch=amd64,dev=nvme]"
		local asan = {
			tool = "asan", first_line = "==4242==ERROR: AddressSanitizer: heap-use-after-free on address 0x60 at pc 0x55",
			excerpt = ASAN_EXCERPT, lines = 4, case = case_a,
		}
		local leak = {
			tool = "leak", first_line = "SUMMARY: AddressSanitizer: 48 byte(s) leaked in 1 allocation(s).",
			excerpt = LEAK_EXCERPT, lines = 1, case = case_b,
		}
		return {
			spec = { asan = true, ubsan = true },
			artifacts = log_dir,
			where_expr = "arch=amd64",
			selectors = { "nvme14m" },
			selection = { case_a, case_b },
			qemu = {
				amd64 = {
					path = "/fake/build/qemu-system-x86_64",
					version = "11.1.90 (v11.1.0-3837-g36df5915b4d)",
					sha256 = ("0123456789abcdef"):rep(4),
					symbols = { asan = true, ubsan = true, gcov = false },
					build_dir = build_dir,
				},
			},
			cases = {
				{ label = case_a, status = "pass", findings = { asan },
					log = log_dir .. "/cases/001-inspect.log" },
				{ label = case_b, status = "fail", findings = { leak },
					err = "guest exited with status 1", log = log_dir .. "/cases/002-features.log" },
			},
			findings = { asan, leak },
		}
	end

	local root = tostring(makac.fs.mktemp_dir("nvmecheck-report-test"))
	local build_dir = tostring(makac.fs.path_join(root, "build"))
	makac.fs.mkdir_p(tostring(makac.fs.path_join(build_dir, "meson-info")))
	makac.fs.write_file(tostring(makac.fs.path_join(build_dir, "meson-info/intro-compilers.json")),
		makac.json.dumps({ host = { c = { id = "gcc", version = "15.2.0",
			full_version = "gcc (GCC) 15.2.0" } } }))

	local md = instrument_report.render(synthetic_run(build_dir, "/fake/artifacts"), OPTS)

	local function has(needle, label)
		report(md:find(needle, 1, true) ~= nil, "report: " .. label,
			("missing %s in:\n%s"):format(show(needle), md))
	end

	has("- nvme-check: `deadbeef` (working tree dirty)", "nvme-check revision")
	has("- instrumentation: `asan,ubsan`", "instrumentation spec")
	has("- artifacts: `/fake/artifacts`", "artifacts path")
	has("- written: `2026-01-02T03:04:05Z`", "timestamp")
	has("ASAN_OPTIONS", "sanitizer environment")
	has("## QEMU binaries", "binaries section")
	has("`/fake/build/qemu-system-x86_64`", "binary path")
	has("11.1.90 (v11.1.0-3837-g36df5915b4d)", "binary version")
	has("`0123456789abcdef`", "sha256 prefix")
	has("| asan, ubsan |", "probed capabilities")
	has("gcc (GCC) 15.2.0", "compiler from the build dir")
	has("- where: `arch=amd64`", "where expression")
	has("- selectors: `nvme14m`", "selectors")
	has("- selected: 2 test-cases", "selected count")
	has("- executed: 2 test-cases", "executed count")
	has("1. `nvme14m:inspect[arch=amd64,dev=nvme]`", "executed case list")
	has("**2 ran (1 pass, 1 fail), 2 sanitizer findings (1 leak, informational).**",
		"counts line")
	has("| 2 | `nvme14m:features[arch=amd64,dev=nvme]` | fail |", "results table")
	has("### Driver errors", "driver errors section")
	has("guest exited with status 1", "driver error text")
	has("### 1. asan in `nvme14m:inspect[arch=amd64,dev=nvme]`", "asan finding heading")
	has("in scope (a string match, not a verdict)", "in-scope note")
	has("- log: `/fake/artifacts/cases/001-inspect.log`", "finding log path")
	has("### 2. leak in `nvme14m:features[arch=amd64,dev=nvme]` (informational)",
		"leak finding is informational")
	has("outside `hw/nvme` (a string match, not a verdict)", "out-of-scope note")
	-- an asan/ubsan run has no coverage data: the section is omitted, not empty
	report(md:find("## Coverage", 1, true) == nil,
		"report: no coverage section without a gcov run", "rendered an empty coverage section")
	has("## Caveats", "caveats section")
	has("recover mode", "caveat: UBSAN recover mode")

	-- the verbatim excerpt really is verbatim
	has(ASAN_EXCERPT, "asan excerpt verbatim")
	report(md:find("README", 1, true) == nil, "report: no stray text", "unexpected content")

	-- the excerpt cap is documented and enforced
	local lines = {}
	for i = 1, 250 do lines[i] = "line " .. i end
	local capped = synthetic_run(build_dir, "/fake/artifacts")
	capped.findings = { { tool = "ubsan", first_line = "runtime error: boom",
		excerpt = table.concat(lines, "\n"), lines = 250, case = "x" } }
	capped.cases = { { label = "x", status = "pass", findings = capped.findings } }
	capped.selection = { "x" }
	local capped_md = instrument_report.render(capped, OPTS)
	report(capped_md:find("(excerpt capped at 200 of 250 lines", 1, true) ~= nil,
		"report: excerpt cap documented", "cap note missing")
	local fence = capped_md:match("```text\n(.-)\n```")
	local kept = 0
	for _ in (fence or ""):gmatch("([^\n]*)\n") do kept = kept + 1 end
	report(kept <= instrument_report.EXCERPT_LINE_CAP, "report: excerpt capped",
		("kept %d lines"):format(kept))

	-- a run with nothing recorded omits the data-driven sections
	local empty = { spec = { gcov = true }, artifacts = "/fake/empty", cases = {}, findings = {}, qemu = {}, selection = {} }
	local empty_md = instrument_report.render(empty, OPTS)
	for _, heading in ipairs({ "## QEMU binaries", "## Selection", "## Results", "## Sanitizer findings" }) do
		report(empty_md:find(heading, 1, true) == nil, "report: omits " .. heading,
			"rendered an empty section")
	end
	report(empty_md:find("- instrumentation: `gcov`", 1, true) ~= nil,
		"report: empty run still has a header", "header missing")

	-- coverage (task05): totals, per-file table, stale-counter honesty
	local function coverage_run(coverage)
		local r = synthetic_run(build_dir, "/fake/artifacts")
		r.spec = { gcov = true }
		r.coverage = coverage
		return r
	end

	local cov_md = instrument_report.render(coverage_run({
		totals = {
			line = { covered = 539, total = 6563, pct = 8.2134 },
			["function"] = { covered = 39, total = 314, pct = 12.4203 },
			branch = { covered = 194, total = 3919, pct = 4.9503 },
		},
		files = {
			{ name = "hw/nvme/ctrl.c", lines_pct = 7.4, functions_pct = 9.2,
				branches_pct = 4.8, covered_lines = 383, uncovered_lines = 4796,
				uncovered_functions = 2,
				uncovered_function_names = { "nvme_abort", "nvme_aer" } },
			{ name = "hw/nvme/dif.c", lines_pct = 0, functions_pct = 0,
				branches_pct = 0, covered_lines = 0, uncovered_lines = 355,
				uncovered_functions = 1,
				uncovered_function_names = { "nvme_dif_rw" } },
		},
		build_dir = "/qemu/build-gcov", source_root = "/qemu", arch = "amd64",
		gcda_cleared = 1376, gcda_cleared_at = "2026-01-02T03:00:00Z",
		json_path = "/fake/artifacts/coverage.json",
		txt_path = "/fake/artifacts/coverage.txt",
	}), OPTS)

	local function cov_has(needle, label)
		report(cov_md:find(needle, 1, true) ~= nil, "report/coverage: " .. label,
			("missing %s in:\n%s"):format(show(needle), cov_md))
	end
	cov_has("## Coverage", "section heading")
	cov_has("- build dir: `/qemu/build-gcov`", "build dir")
	cov_has("- source root: `/qemu`", "source root")
	cov_has("| line | 539 | 6563 | 8.2 % |", "line totals to one decimal")
	cov_has("| function | 39 | 314 | 12.4 % |", "function totals")
	cov_has("| branch | 194 | 3919 | 5.0 % |", "branch totals")
	cov_has("| `hw/nvme/ctrl.c` | 7.4 % | 9.2 % | 4.8 % | 4796 | 2 |",
		"per-file row")
	cov_has("Files this selection never executed at all (0 % lines): hw/nvme/dif.c.",
		"0 % files called out")
	cov_has("`hw/nvme/dif.c`: nvme_dif_rw", "never-executed function names")
	cov_has("1376 `.gcda`", "stale counters cleared")
	cov_has("`2026-01-02T03:00:00Z`", "when they were cleared")
	cov_has("`/fake/artifacts/coverage.json`", "gcovr JSON path")
	cov_has("`/fake/artifacts/coverage.txt`", "gcovr text path")

	-- a metric the build has no data for stays honest rather than printing 0 %
	local na_md = instrument_report.render(coverage_run({
		totals = {
			line = { covered = 0, total = 10, pct = 0 },
			["function"] = { covered = 0, total = 1, pct = 0 },
			branch = { covered = 0, total = 0, pct = nil },
		},
		files = {},
		build_dir = "/qemu/build-gcov", source_root = "/qemu",
	}), OPTS)
	report(na_md:find("| branch | 0 | 0 | n/a |", 1, true) ~= nil,
		"report/coverage: unavailable metric is n/a", ("got:\n%s"):format(na_md))

	-- coverage requested but produced nothing: say so, with error and build dir
	local cov_err_md = instrument_report.render(coverage_run({
		err = "gcovr failed (exit 1): no .gcda found",
		build_dir = "/qemu/build-gcov",
	}), OPTS)
	report(cov_err_md:find("Coverage was requested but produced nothing.", 1, true) ~= nil
			and cov_err_md:find("no .gcda found", 1, true) ~= nil
			and cov_err_md:find("`/qemu/build-gcov`", 1, true) ~= nil,
		"report/coverage: failure names the error and the build dir",
		("got:\n%s"):format(cov_err_md))

	-- write() lands report.md in the artifacts root and returns its path
	local artifacts = instrument.prepare_artifacts(tostring(makac.fs.path_join(root, "artifacts")))
	local run = synthetic_run(build_dir, artifacts)
	local path = instrument_report.write({ run = run, artifacts = artifacts, timestamp = OPTS.timestamp, revision = OPTS.revision })
	report(path == tostring(makac.fs.path_join(artifacts, "report.md")),
		"write: report.md in the artifacts root", ("got %s"):format(show(path)))
	report(makac.fs.stat(path) ~= nil, "write: report.md exists", "no file written")
	local written = makac.fs.read_file(path) or ""
	report(written == instrument_report.render(run, { timestamp = OPTS.timestamp, revision = OPTS.revision }),
		"write: content is render()'s", "content mismatch")

	expect_err("write: no artifacts root refused",
		function() instrument_report.write({ run = { spec = { asan = true }, cases = {}, findings = {}, qemu = {} } }) end,
		{ "artifacts" })

	rmrf(root)
end

-- --- summary ------------------------------------------------------------------

print(("\n%d passed, %d failed"):format(total - failed, failed))
os.exit(failed == 0 and 0 or 1)
