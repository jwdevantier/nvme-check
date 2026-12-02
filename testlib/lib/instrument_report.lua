-- SPDX-FileCopyrightText: 2026 Jesper Wendel Devantier
-- SPDX-License-Identifier: BSD-2-Clause
--
-- testlib/lib/instrument_report.lua
-- Render `<artifacts>/report.md`: the human-readable record of one
-- instrumented run.
--
-- The renderer is deliberately data-driven: everything it prints comes from
-- `instrument.state()` (the run record the drivers fill in), plus three facts
-- it gathers itself because they are report metadata, not run data — the
-- nvme-check revision, the timestamp, and the QEMU build's compiler (read from
-- meson's `intro-compilers.json` when the build dir has one). It never re-runs
-- QEMU and never re-derives a result.
--
-- Contract:
--
--   * `M.write(opts)` renders and writes `<artifacts>/report.md`, returning its
--     path; `M.render(run, opts)` returns the Markdown without touching disk
--     (the unit tests use it with a synthetic run record).
--   * Sections appear in this order: header (revisions, binaries, sanitizer
--     env), selection, results, sanitizer findings, coverage, caveats. A
--     section whose data is absent is omitted — never rendered empty.
--   * Sanitizer excerpts are verbatim, capped at EXCERPT_LINE_CAP lines (the
--     cap is stated in the report); leak findings are called informational.
--   * Coverage is task05's: `hw/nvme` totals from gcovr's JSON, then a
--     per-file table sorted by uncovered lines. A gcov run also leaves
--     coverage.json / coverage.txt next to the report; a run that requested
--     coverage but got none says so, with the error and the build dir.

local instrument = require("pkgs/nvmecheck/instrument")

local M = {}

-- The documented excerpt cap. Long enough for a full ASan report with a deep
-- stack; short enough that a fuzzer-grade flood cannot bloat report.md (the
-- per-case log keeps the untruncated output).
M.EXCERPT_LINE_CAP = 200

local CAPABILITY_ORDER = { "asan", "ubsan", "gcov" }

-- --- small helpers ---------------------------------------------------------

---@param spec? table<string, boolean>
---@return string
local function spec_text(spec)
	if spec == nil then return "(none)" end
	local names = {}
	for _, name in ipairs(CAPABILITY_ORDER) do
		if spec[name] then names[#names + 1] = name end
	end
	return #names > 0 and table.concat(names, ",") or "(none)"
end

---@param s string
---@return string
local function code(s)
	return "`" .. tostring(s):gsub("`", "'") .. "`"
end

---@param s string
---@return string
local function cell(s)
	return (tostring(s):gsub("|", "\\|"):gsub("\n", " "))
end

---@param s string
---@return string[]
local function split_lines(s)
	local lines = {}
	for line in (s .. "\n"):gmatch("([^\n]*)\n") do
		lines[#lines + 1] = (line:gsub("\r$", ""))
	end
	if #lines > 0 and lines[#lines] == "" then lines[#lines] = nil end
	return lines
end

-- revision() -> { commit, dirty }|nil
-- Best effort: a run outside a git checkout (or without git) still gets a
-- report, just without the revision line.
---@return { commit: string, dirty: boolean }|nil
local function revision()
	local dir = SCRIPT_DIR or tostring(makac.fs.cwd():path())
	local ok, res = pcall(makac.exec, { "git", "-C", dir, "rev-parse", "HEAD" })
	if not ok or res.code ~= 0 then return nil end
	local commit = res.stdout:gsub("%s+$", "")
	if commit == "" then return nil end
	local ok_status, status = pcall(makac.exec, { "git", "-C", dir, "status", "--porcelain" })
	local dirty = ok_status and status.code == 0 and status.stdout ~= ""
	return { commit = commit, dirty = dirty }
end

-- compiler_version(build_dir) -> string|nil
-- QEMU's `--version` names the QEMU revision, not the compiler; meson records
-- the latter in the build dir. Absent (hand-written build dir, non-meson
-- build) simply means no toolchain line.
---@param build_dir string
---@return string|nil
local function compiler_version(build_dir)
	local path = tostring(makac.fs.path_join(build_dir, "meson-info/intro-compilers.json"))
	local text = makac.fs.read_file(path)
	if not text then return nil end
	local ok, data = pcall(makac.json.loads, text)
	if not ok or type(data) ~= "table" or type(data.host) ~= "table" then return nil end
	local c = data.host.c or data.host.cpp
	if type(c) ~= "table" then return nil end
	return c.full_version or c.version
end

---@param name string
---@param env table<string, string>
---@return string
local function env_entry(name, env)
	local value = env[name]
	if value == nil or value == "" then return code(name) .. " (unset)" end
	return code(name .. "=" .. value)
end

---@param opts table
---@return string
local function revision_line(opts)
	local rev = opts.revision
	if rev == nil then rev = revision() end
	if rev == false or rev == nil then return "(revision unavailable)" end
	return code(rev.commit)
		.. (rev.dirty and " (working tree dirty)" or " (working tree clean)")
end

-- --- sections ---------------------------------------------------------------

---@param out string[]
---@param run InstrumentRun
---@param opts table
local function header(out, run, opts)
	out[#out + 1] = "# Instrumented run"
	out[#out + 1] = ""
	out[#out + 1] = "- nvme-check: " .. revision_line(opts)
	out[#out + 1] = "- instrumentation: " .. code(spec_text(run.spec))
	if run.artifacts then out[#out + 1] = "- artifacts: " .. code(run.artifacts) end
	out[#out + 1] = "- written: " .. code(opts.timestamp or os.date("!%Y-%m-%dT%H:%M:%SZ"))
	local env = makac.env.all()
	out[#out + 1] = "- sanitizer environment: " .. env_entry("ASAN_OPTIONS", env)
		.. ", " .. env_entry("UBSAN_OPTIONS", env)
	out[#out + 1] = ""
	out[#out + 1] = "QEMU is spawned by this harness, so the values above are the ones"
		.. " the instrumented binaries ran under."
	out[#out + 1] = ""
	out[#out + 1] = "The whole QEMU binary is instrumented; this suite drives its `hw/nvme`"
		.. " device, and a sanitizer finding is reported wherever in QEMU it occurs."
end

---@param out string[]
---@param run InstrumentRun
local function binaries(out, run)
	local arches = {}
	for arch in pairs(run.qemu) do arches[#arches + 1] = arch end
	if #arches == 0 then return end
	table.sort(arches)

	out[#out + 1] = ""
	out[#out + 1] = "## QEMU binaries"
	out[#out + 1] = ""
	out[#out + 1] = "| arch | binary | version | sha256 | probed capabilities | build dir | compiler |"
	out[#out + 1] = "| --- | --- | --- | --- | --- | --- | --- |"
	for _, arch in ipairs(arches) do
		local probe = run.qemu[arch]
		local caps = {}
		for _, name in ipairs(CAPABILITY_ORDER) do
			if probe.symbols and probe.symbols[name] then caps[#caps + 1] = name end
		end
		local compiler = probe.build_dir and compiler_version(probe.build_dir) or nil
		out[#out + 1] = ("| %s | %s | %s | %s | %s | %s | %s |"):format(
			arch,
			code(probe.path),
			cell(probe.version or "(unknown)"),
			probe.sha256 and code(probe.sha256:sub(1, 16)) or "(unknown)",
			#caps > 0 and table.concat(caps, ", ") or "(none)",
			probe.build_dir and code(probe.build_dir) or "(unknown)",
			cell(compiler or "(unknown)"))
	end
	out[#out + 1] = ""
	out[#out + 1] = "Capabilities are a symbol scan of each binary (not a build-system"
		.. " guess); the sha256 prefix identifies the exact file."
end

---@param out string[]
---@param run InstrumentRun
local function selection(out, run)
	local executed = run.cases or {}
	if run.where_expr == nil and #(run.selectors or {}) == 0
		and #executed == 0 and #(run.selection or {}) == 0 then
		return
	end

	out[#out + 1] = ""
	out[#out + 1] = "## Selection"
	out[#out + 1] = ""
	out[#out + 1] = "- where: " .. code(run.where_expr ~= nil and run.where_expr ~= ""
		and run.where_expr or "(none)")
	out[#out + 1] = "- selectors: " .. code(#(run.selectors or {}) > 0
		and table.concat(run.selectors, " ") or "(none)")
	out[#out + 1] = ("- selected: %d test-case%s"):format(#(run.selection or {}),
		#(run.selection or {}) == 1 and "" or "s")
	out[#out + 1] = ("- executed: %d test-case%s"):format(#executed,
		#executed == 1 and "" or "s")

	if #executed > 0 then
		out[#out + 1] = ""
		out[#out + 1] = "### Executed test-cases"
		out[#out + 1] = ""
		for i, case in ipairs(executed) do
			out[#out + 1] = ("%d. %s"):format(i, code(case.label))
		end
	end
end

---@param cases InstrumentCase[]
---@param status string
---@return integer
local function count_status(cases, status)
	local n = 0
	for _, case in ipairs(cases) do
		if case.status == status then n = n + 1 end
	end
	return n
end

---@param out string[]
---@param run InstrumentRun
local function results(out, run)
	local cases = run.cases or {}
	local findings = run.findings or {}
	if #cases == 0 and #findings == 0 then return end

	local leaks = 0
	for _, finding in ipairs(findings) do
		if finding.tool == "leak" then leaks = leaks + 1 end
	end

	local statuses = { "pass", "fail", "sanitizer-crash", "timeout" }
	local counts = {}
	for _, status in ipairs(statuses) do
		local n = count_status(cases, status)
		if n > 0 then counts[#counts + 1] = ("%d %s"):format(n, status) end
	end
	out[#out + 1] = ""
	out[#out + 1] = "## Results"
	out[#out + 1] = ""
	out[#out + 1] = ("**%d ran (%s), %d sanitizer finding%s%s.**"):format(
		#cases,
		#counts > 0 and table.concat(counts, ", ") or "no cases recorded",
		#findings, #findings == 1 and "" or "s",
		leaks > 0 and (" (%d leak, informational)"):format(leaks) or "")

	if #cases > 0 then
		out[#out + 1] = ""
		out[#out + 1] = "| # | test-case | status |"
		out[#out + 1] = "| --- | --- | --- |"
		for i, case in ipairs(cases) do
			out[#out + 1] = ("| %d | %s | %s |"):format(i, code(case.label), case.status)
		end
	end

	local failed = {}
	for _, case in ipairs(cases) do
		if case.err ~= nil and case.err ~= "" then failed[#failed + 1] = case end
	end
	if #failed > 0 then
		out[#out + 1] = ""
		out[#out + 1] = "### Driver errors"
		for _, case in ipairs(failed) do
			out[#out + 1] = ""
			out[#out + 1] = "#### " .. code(case.label)
			out[#out + 1] = ""
			out[#out + 1] = "```text"
			out[#out + 1] = tostring(case.err):gsub("\n$", "")
			out[#out + 1] = "```"
		end
	end
end

---@param excerpt string
---@return string, boolean
local function cap_excerpt(excerpt)
	local lines = split_lines(excerpt)
	if #lines <= M.EXCERPT_LINE_CAP then return excerpt, false end
	local kept = {}
	for i = 1, M.EXCERPT_LINE_CAP do kept[i] = lines[i] end
	return table.concat(kept, "\n"), true
end

---@param state InstrumentRun
---@param label string
---@return string|nil
local function case_log(state, label)
	for _, case in ipairs(state.cases or {}) do
		if case.label == label then return case.log end
	end
	return nil
end

---@param out string[]
---@param run InstrumentRun
local function findings(out, run)
	local list = run.findings or {}
	if #list == 0 then return end

	local informational = 0
	for _, finding in ipairs(list) do
		if finding.tool == "leak" then informational = informational + 1 end
	end

	out[#out + 1] = ""
	out[#out + 1] = "## Sanitizer findings"
	out[#out + 1] = ""
	out[#out + 1] = ("%d finding%s; leaks are informational%s."):format(
		#list, #list == 1 and "" or "s",
		informational > 0 and " and are not counted as failures" or " and never fail a run")

	for i, finding in ipairs(list) do
		local label = finding.case or "(unknown case)"
		out[#out + 1] = ""
		out[#out + 1] = ("### %d. %s in %s%s"):format(i, finding.tool, code(label),
			finding.tool == "leak" and " (informational)" or "")
		out[#out + 1] = ""
		out[#out + 1] = "- first line: " .. code(finding.first_line)
		local in_scope = (finding.excerpt or ""):find("hw/nvme", 1, true) ~= nil
		out[#out + 1] = "- scope: " .. (in_scope
			and "`hw/nvme` appears in the excerpt — in scope (a string match, not a verdict)"
			or "`hw/nvme` does not appear in the excerpt — outside `hw/nvme` (a string match, not a verdict)")
		local log = case_log(run, label)
		if log then out[#out + 1] = "- log: " .. code(log) end

		local text, truncated = cap_excerpt(finding.excerpt or "")
		out[#out + 1] = ""
		out[#out + 1] = "```text"
		out[#out + 1] = text
		out[#out + 1] = "```"
		if truncated then
			out[#out + 1] = ""
			out[#out + 1] = ("_(excerpt capped at %d of %d lines; the log above holds the"
				.. " untruncated output)_"):format(M.EXCERPT_LINE_CAP, finding.lines or 0)
		end
	end
end

-- pct_text(pct) -> "62.3 %" / "n/a"
---@param value number|nil
---@return string
local function pct_text(value)
	if value == nil then return "n/a" end
	return ("%.1f %%"):format(value)
end

---@param out string[]
---@param run InstrumentRun
local function coverage(out, run)
	local cov = run.coverage
	if cov == nil and not (run.spec ~= nil and run.spec.gcov) then return end

	out[#out + 1] = ""
	out[#out + 1] = "## Coverage"
	out[#out + 1] = ""

	if cov == nil then
		out[#out + 1] = "Coverage was requested but never collected (the run ended"
			.. " before gcovr ran)."
		return
	end

	if cov.err ~= nil then
		out[#out + 1] = "Coverage was requested but produced nothing."
		out[#out + 1] = ""
		out[#out + 1] = "- error: " .. code(cov.err)
		if cov.build_dir then out[#out + 1] = "- build dir: " .. code(cov.build_dir) end
		if cov.source_root then
			out[#out + 1] = "- source root: " .. code(cov.source_root)
		end
		return
	end

	out[#out + 1] = "`hw/nvme` from gcovr's JSON, for exactly the selection above."
	out[#out + 1] = ""
	out[#out + 1] = "- build dir: " .. code(cov.build_dir or "(unknown)")
	out[#out + 1] = "- source root: " .. code(cov.source_root or "(unknown)")
	if cov.arch then out[#out + 1] = "- arch: " .. code(cov.arch) end
	if #(cov.other_build_dirs or {}) > 0 then
		out[#out + 1] = "- also gcov-built, not used (one build dir per report): "
			.. table.concat(cov.other_build_dirs, ", ")
	end

	local t = cov.totals
	out[#out + 1] = ""
	out[#out + 1] = "| metric | covered | total | percent |"
	out[#out + 1] = "| --- | --- | --- | --- |"
	for _, name in ipairs({ "line", "function", "branch" }) do
		local m = t[name]
		out[#out + 1] = ("| %s | %d | %d | %s |"):format(
			name, m.covered, m.total, pct_text(m.pct))
	end

	local files = cov.files or {}
	if #files > 0 then
		out[#out + 1] = ""
		out[#out + 1] = "Per-file, sorted by uncovered lines (`uncovered lines` = lines in"
			.. " the file this selection never executed):"
		out[#out + 1] = ""
		out[#out + 1] = "| file | line % | function % | branch % | uncovered lines"
			.. " | never-executed functions |"
		out[#out + 1] = "| --- | --- | --- | --- | --- | --- |"
		for _, file in ipairs(files) do
			out[#out + 1] = ("| %s | %s | %s | %s | %d | %d |"):format(
				code(file.name), pct_text(file.lines_pct),
				pct_text(file.functions_pct), pct_text(file.branches_pct),
				file.uncovered_lines or 0, file.uncovered_functions or 0)
		end

		local untouched, never_ran = {}, {}
		for _, file in ipairs(files) do
			if file.covered_lines == 0 then untouched[#untouched + 1] = file.name end
			if #(file.uncovered_function_names or {}) > 0 then
				never_ran[#never_ran + 1] = ("%s: %s"):format(code(file.name),
					table.concat(file.uncovered_function_names, ", "))
			end
		end
		if #untouched > 0 then
			out[#out + 1] = ""
			out[#out + 1] = "Files this selection never executed at all (0 % lines): "
				.. table.concat(untouched, ", ") .. "."
		end
		if #never_ran > 0 then
			out[#out + 1] = ""
			out[#out + 1] = "Never-executed functions:"
			out[#out + 1] = ""
			for _, line in ipairs(never_ran) do out[#out + 1] = "- " .. line end
		end
	end

	out[#out + 1] = ""
	if cov.gcda_cleared ~= nil then
		out[#out + 1] = ("- stale counters: %d `.gcda` file(s) under %s were deleted at %s,"
			.. " before this run — the numbers above are this run's alone."):format(
			cov.gcda_cleared, code(cov.build_dir or "(unknown)"),
			code(cov.gcda_cleared_at or "(unknown time)"))
	else
		out[#out + 1] = "- stale counters: this run did not clear `.gcda`, so the numbers"
			.. " may include earlier runs."
	end
	if cov.json_path then
		out[#out + 1] = "- gcovr JSON: " .. code(cov.json_path)
		if cov.txt_path then
			out[#out + 1] = "- gcovr text summary: " .. code(cov.txt_path)
		end
	end
end

---@param out string[]
local function caveats(out)
	out[#out + 1] = ""
	out[#out + 1] = "## Caveats"
	out[#out + 1] = ""
	out[#out + 1] = "- Sanitizers only report on the paths a run executed. A clean run is"
		.. " not a security statement."
	out[#out + 1] = "- UBSAN runs in recover mode: it prints `runtime error:` and QEMU keeps"
		.. " going, so a UBSAN finding never changes a test-case's status."
	out[#out + 1] = "- An ASAN abort kills that QEMU instance; in a gcov build the case's"
		.. " `.gcda` counters are never flushed, so its coverage is incomplete."
	out[#out + 1] = "- LeakSanitizer output is informational (`ASAN_OPTIONS=detect_leaks=0`"
		.. " is the recommended value) and never fails a run."
	out[#out + 1] = "- Coverage, when present, measures exactly this selection — not the"
		.. " whole of `hw/nvme`."
end

-- --- public API -------------------------------------------------------------

-- render(run, opts) -> markdown
-- opts: { timestamp?: string, revision?: {commit,dirty}|false, artifacts?: string }
---@param run? InstrumentRun
---@param opts? table
---@return string
function M.render(run, opts)
	opts = opts or {}
	run = run or instrument.state()
	assert(type(run) == "table", "instrument_report.render: a run record is required")

	local out = {}
	header(out, run, opts)
	binaries(out, run)
	selection(out, run)
	results(out, run)
	findings(out, run)
	coverage(out, run)
	caveats(out)
	return table.concat(out, "\n") .. "\n"
end

-- write(opts) -> path
-- opts: { run?: InstrumentRun, artifacts?: string, timestamp?: string,
--         revision?: {commit,dirty}|false }
---@param opts? table
---@return string
function M.write(opts)
	opts = opts or {}
	local run = opts.run or instrument.state()
	local artifacts = opts.artifacts or run.artifacts
	assert(type(artifacts) == "string" and artifacts ~= "",
		"instrument_report.write: the run has no artifacts root")
	local path = tostring(makac.fs.path_join(artifacts, "report.md"))
	makac.fs.write_file(path, M.render(run, opts))
	return path
end

return M
