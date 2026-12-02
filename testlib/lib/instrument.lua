-- SPDX-FileCopyrightText: 2026 Jesper Wendel Devantier
-- SPDX-License-Identifier: BSD-2-Clause
--
-- testlib/lib/instrument.lua
-- Instrumentation mode: is this QEMU build instrumented, did exercising
-- `hw/nvme` upset a sanitizer, which `hw/nvme` code did the run execute?
--
-- The module is the single place that knows the shape of an instrumentation
-- run. It never builds QEMU and never launches it: it *probes* a binary the
-- developer already built (symbol scan + `--version`), collects QEMU's own
-- stderr from the drivers, scans it for sanitizer reports verbatim, and keeps
-- the run record the report writer later serialises.
--
-- Contract:
--
--   * One run per process (`require` caches the module). `M.begin_run` resets
--     the record and writes `<artifacts>/selection.txt`; `M.record` appends one
--     case and its per-case log; `M.state()` hands the record to the reporter.
--   * `M.parse` / `M.probe` / `M.prepare_artifacts` are pure and usable before
--     a run starts; `M.require_capabilities` is what refuses to run a binary
--     that lacks a requested capability.
--   * Findings never abort anything: `M.scan` reports what it saw, the drivers
--     keep going, and the runner decides the exit code after the report.
--   * LeakSanitizer output is *informational* (`tool = "leak"`): QEMU's own
--     harnesses run with `detect_leaks=0`, so a leak must not fail a run.
--
-- Artifacts layout (all owned by `nvme-check`, guarded by M.MARKER):
--
--   <artifacts>/.nvme-check-instrument-root
--   <artifacts>/selection.txt       where:/selectors:/<suite>:<case> lines
--   <artifacts>/cases/NNN-<label>.log   header, findings, raw QEMU output
--   <artifacts>/report.md               written by the reporter
--   <artifacts>/coverage.json, coverage.txt   gcovr's own output (gcov runs)
--
-- See site/src/instrumentation.md (the user-facing page) and
-- logs/task01.notes.md (probe commands, ASan's permanent makecontext WARNING,
-- `.gcda` layout).
--
-- One instance per process, whichever name it is reached by:
-- 'pkgs/nvmecheck/instrument' (the runner, the reporter) and './instrument'
-- (a package's own lib/ modules, e.g. the drivers) both load this file, and
-- require() caches by name — so both spellings must hand out the same module
-- or the drivers would look at an empty run record.

local CANONICAL = "pkgs/nvmecheck/instrument"
local previous = package.loaded[CANONICAL]
if previous ~= nil then return previous end

local M = {}

-- The marker that says "nvme-check owns this directory": only a directory
-- carrying it is ever wiped, and only an existing instrumentation root is ever
-- reused. Absence of the marker is a refusal, never an implicit adoption.
M.MARKER = ".nvme-check-instrument-root"

-- The capabilities a spec may request, and the symbols that prove each one is
-- compiled in. Patterns are matched verbatim (`plain find`), so they are cheap
-- and cannot accidentally regex-match.
---@type table<string, string[]>
local CAPABILITIES = {
	asan = { "__asan_report_", "__asan_init" },
	ubsan = { "__ubsan_handle_" },
	gcov = { "__gcov_" },
}

---@type string[]
local CAPABILITY_ORDER = { "asan", "ubsan", "gcov" }

---@class InstrumentProbe
---@field path string canonical binary path
---@field version? string `QEMU emulator version ...` payload
---@field sha256 string hex digest of the binary
---@field symbols table<string, boolean> asan/ubsan/gcov presence
---@field build_dir string directory holding the binary (meson build dir)
---@field symbol_command string the command that produced the symbol table

---@class InstrumentFinding
---@field tool "asan"|"ubsan"|"leak"
---@field first_line string the trigger line, verbatim
---@field excerpt string the whole report block, verbatim, newline-joined
---@field lines integer number of lines in `excerpt`

---@class InstrumentCase
---@field label string
---@field status "pass"|"fail"|"sanitizer-crash"|"timeout"
---@field qemu_text? string raw QEMU stderr/stdout for this case
---@field guest_stdout? string
---@field guest_stderr? string
---@field err? string
---@field findings InstrumentFinding[]
---@field log? string path of the per-case log

---@class InstrumentRun
---@field spec? table<string, boolean> parsed requested capabilities
---@field artifacts? string absolute artifacts root
---@field cases InstrumentCase[]
---@field findings InstrumentFinding[]
---@field qemu table<string, InstrumentProbe> probe results by arch
---@field selection string[]
---@field where_expr? string
---@field selectors string[]
---@field gcda_cleared table<string, integer> build dir -> count removed
---@field gcda_cleared_at table<string, string> build dir -> ISO time of that clear
---@field coverage? table gcovr summary from M.coverage()

---@type InstrumentRun
local run = {
	cases = {},
	findings = {},
	qemu = {},
	selection = {},
	selectors = {},
	gcda_cleared = {},
	gcda_cleared_at = {},
}

---@type table<string, InstrumentProbe>
local probes = {}

-- --- helpers ----------------------------------------------------------------

---@param fmt string
---@param ... any
local function fail(fmt, ...)
	error("instrument: " .. fmt:format(...), 0)
end

-- absolute(p): make a path absolute against makac's cwd and canonicalise it
-- when possible (`readlink -f` resolves symlinks and missing tails alike; if
-- the tool does not exist the joined path is still usable).
---@param p string
---@return string
local function absolute(p)
	local path = p
	if path:sub(1, 1) ~= "/" then
		path = tostring(makac.fs.path_join(tostring(makac.fs.cwd():path()), path))
	end
	local ok, res = pcall(makac.exec, { "readlink", "-f", path })
	if ok and res.code == 0 then
		local out = res.stdout:gsub("\r?\n$", "")
		if out ~= "" then return out end
	end
	return path
end

---@param p string
---@return string|nil
local function parent_dir(p)
	return p:match("^(.*)/[^/]+$")
end

---@param p string
---@return boolean
local function is_dir(p)
	local st = makac.fs.stat(p)
	return st ~= nil and st.type == "dir"
end

-- --- capability spec --------------------------------------------------------

-- parse(spec) -> { asan = true, ... }
-- The spec is the one thing that decides *what* a run needs; an empty or
-- missing spec is a programming error, not "no instrumentation".
---@param spec string
---@return table<string, boolean>
function M.parse(spec)
	if type(spec) ~= "string" or spec:match("^%s*$") then
		fail("empty capability spec; expected a comma-separated list of %s",
			table.concat(CAPABILITY_ORDER, ", "))
	end
	local parsed = {}
	local seen = {}
	for token in spec:gmatch("[^,]+") do
		local name = token:match("^%s*(.-)%s*$")
		if name ~= "" then
			if not CAPABILITIES[name] then
				fail("unknown capability '%s' (valid: %s)", name,
					table.concat(CAPABILITY_ORDER, ", "))
			end
			parsed[name] = true
			seen[#seen + 1] = name
		end
	end
	if #seen == 0 then
		fail("empty capability spec; expected a comma-separated list of %s",
			table.concat(CAPABILITY_ORDER, ", "))
	end
	return parsed
end

-- enabled() -> true once a run has been begun with a spec.
---@return boolean
function M.enabled()
	return run.spec ~= nil
end

-- requested() -> the parsed spec of the current run, or nil.
---@return table<string, boolean>|nil
function M.requested()
	return run.spec
end

-- --- probing a QEMU binary --------------------------------------------------

-- symbol_table(bin) -> text, command
-- `nm -a` is the probe that works on these builds (symbols are kept); readelf
-- and strings are fallbacks for a build whose nm is unavailable. A binary
-- without symbols at all is a probe failure, named as such.
---@param bin string
---@return string, string
local function symbol_table(bin)
	local tried = {}
	for _, argv in ipairs({
		{ "nm", "-a", bin },
		{ "readelf", "-Ws", bin },
		{ "strings", bin },
	}) do
		local res
		local ok = pcall(function() res = makac.exec(argv) end)
		tried[#tried + 1] = table.concat(argv, " ")
		if ok and res.code == 0 and res.stdout ~= "" then
			return res.stdout, argv[1]
		end
	end
	fail("symbol probe failed for %s; tried: %s", bin, table.concat(tried, "; "))
end

-- probe(bin) -> InstrumentProbe (cached per canonical path)
-- Cheap and side-effect free: it never runs QEMU's machine, only `--version`.
---@param bin string
---@return InstrumentProbe
function M.probe(bin)
	if type(bin) ~= "string" or bin == "" then
		fail("probe: QEMU binary path is required")
	end
	local path = absolute(bin)
	local cached = probes[path]
	if cached then return cached end

	local st = makac.fs.stat(path)
	if st == nil then
		fail("QEMU binary does not exist: %s", path)
	end
	if st.type ~= "file" and st.type ~= "link" then
		fail("QEMU binary is not a file: %s (type: %s)", path, st.type)
	end

	local version_argv = { path, "--version" }
	local version_res
	local ok, err = pcall(function() version_res = makac.exec(version_argv) end)
	if not ok then
		fail("cannot execute %s (tried: %s): %s", path,
			table.concat(version_argv, " "), tostring(err))
	end
	local version = nil
	if version_res.code == 0 then
		version = version_res.stdout:match("QEMU emulator version%s+([^\r\n]+)")
	end

	local sha = makac.fs.sha256(path)
	if sha == nil then
		fail("cannot hash %s", path)
	end

	local table_text, symbol_command = symbol_table(path)
	local symbols = {}
	for name, patterns in pairs(CAPABILITIES) do
		local found = false
		for _, pattern in ipairs(patterns) do
			if table_text:find(pattern, 1, true) then
				found = true
				break
			end
		end
		symbols[name] = found
	end

	local probe = {
		path = path,
		version = version,
		sha256 = sha,
		symbols = symbols,
		build_dir = parent_dir(path) or path,
		symbol_command = symbol_command,
	}
	probes[path] = probe
	return probe
end

-- --- announcing what a binary carries --------------------------------------

-- capabilities_text(probe) -> "asan=yes ubsan=yes gcov=no"
---@param probe InstrumentProbe
---@return string
function M.capabilities_text(probe)
	local parts = {}
	for _, name in ipairs(CAPABILITY_ORDER) do
		parts[#parts + 1] = ("%s=%s"):format(name, probe.symbols[name] and "yes" or "no")
	end
	return table.concat(parts, " ")
end

-- leak_warning(spec, env) -> string|nil
-- A sanitizer run without `detect_leaks=0` buries real findings under QEMU's
-- own at-exit leak reports; QEMU's own harnesses disable leak detection for
-- exactly that reason, hence the recommendation.
---@param spec? table<string, boolean>
---@param env table<string, string>
---@return string|nil
function M.leak_warning(spec, env)
	if spec == nil or not (spec.asan or spec.ubsan) then return nil end
	local opts = env.ASAN_OPTIONS or ""
	if opts:find("detect_leaks=0", 1, true) then return nil end
	return ("ASAN_OPTIONS %s; QEMU's own leaks would flood the logs"
		.. " — export ASAN_OPTIONS=detect_leaks=0"):format(
		opts == "" and "is unset" or ("is " .. opts))
end

-- Per process, not per run: a binary is announced once however many cases use
-- it, and the leak warning appears at most once.
---@type table<string, boolean>
local announced = {}
local warned_leaks = false

-- announce(probe): the one line both lanes print when a binary is first
-- probed (what it carries, where it was built), plus the one-time
-- ASAN_OPTIONS warning. Kept here so the wording lives in exactly one place.
---@param probe InstrumentProbe
function M.announce(probe)
	if not announced[probe.path] then
		announced[probe.path] = true
		print(("  qemu %s: %s (build dir %s)"):format(probe.path,
			M.capabilities_text(probe), probe.build_dir))
	end
	if warned_leaks then return end
	local warning = M.leak_warning(run.spec, makac.env.all())
	if warning ~= nil then
		warned_leaks = true
		io.stderr:write("  warning: " .. warning .. "\n")
	end
end

-- require_capabilities(bin, arch) -> probe
-- Probes (cached), then refuses to run when a *requested* capability is not
-- compiled in — naming the binary and every missing capability, with the full
-- requested/found table so the message is self-explanatory. A requested gcov
-- also clears stale `.gcda` once per build dir (numbers must be the run's own).
---@param bin string
---@param arch? string
---@return InstrumentProbe
function M.require_capabilities(bin, arch)
	local requested = run.spec
	if requested == nil then
		fail("require_capabilities() called before begin_run()")
	end

	local probe = M.probe(bin)
	M.announce(probe)

	local missing = {}
	local requested_names, found_names = {}, {}
	for _, name in ipairs(CAPABILITY_ORDER) do
		if requested[name] then
			requested_names[#requested_names + 1] = name
			if probe.symbols[name] then
				found_names[#found_names + 1] = name
			else
				missing[#missing + 1] = name
			end
		end
	end

	if #missing > 0 then
		fail("%s is not instrumented with requested capability %s\n" ..
			"  requested: %s\n" ..
			"  found:     %s\n" ..
			"  probe:     %s (symbol scan, no fallback to an uninstrumented run)",
			probe.path, table.concat(missing, ","),
			table.concat(requested_names, ","),
			#found_names > 0 and table.concat(found_names, ",") or "(none)",
			probe.symbol_command)
	end

	if requested.gcov and run.gcda_cleared[probe.build_dir] == nil then
		run.gcda_cleared[probe.build_dir] = M.clean_gcda(probe.build_dir)
		run.gcda_cleared_at[probe.build_dir] = os.date("!%Y-%m-%dT%H:%M:%SZ")
	end

	if arch ~= nil then M.qemu_record(arch, probe) end
	return probe
end

-- --- scanning QEMU's own output ---------------------------------------------

-- A report block continues while the next line looks like report body: ASan
-- stack frames and allocation notes are indented, summaries and the DEADLYSIGNAL
-- banner are not, and a real ASan report has blank lines *between* its sections
-- (stack, "0x… is located", "allocated by", SUMMARY), so a blank line alone
-- does not end a block — only the absence of further report body does.
---@param line string
---@return boolean
local function is_report_body(line)
	return line:match("^%s") ~= nil
		or line:match("^SUMMARY:") ~= nil
		or line:match("^==%d*==") ~= nil
		or line:match("^AddressSanitizer:") ~= nil
		or line:match("^READ of") ~= nil
		or line:match("^WRITE of") ~= nil
		or line:match("^allocated by") ~= nil
		or line:match("^freed by") ~= nil
		or line:match("^previously allocated") ~= nil
		or line:match("^Direct leak of") ~= nil
		or line:match("^Indirect leak of") ~= nil
		or line:match("^0x%x+ is located") ~= nil
		or line:match("^%d+ byte%(s%) in") ~= nil
end

-- find_summary(lines, from) -> index|nil
-- ASan/LeakSanitizer reports end with a `SUMMARY:` line; when one is nearby the
-- whole report (blank lines included) is kept verbatim. A new error banner in
-- between means the previous report never got its summary (hard crash).
---@param lines string[]
---@param from integer
---@return integer|nil
local function find_summary(lines, from)
	local limit = math.min(#lines, from + 500)
	for k = from + 1, limit do
		local line = lines[k]
		if line:match("^SUMMARY:") then return k end
		if line:find("AddressSanitizer:DEADLYSIGNAL", 1, true)
			or line:find("ERROR: AddressSanitizer", 1, true)
			or line:find("ERROR: LeakSanitizer", 1, true) then
			return nil
		end
	end
	return nil
end

-- classify(line) -> tool|nil
-- Leak output is checked first: a leak summary is a SUMMARY: AddressSanitizer
-- line that also mentions bytes leaked, and it must not count as a finding that
-- fails a run.
---@param line string
---@return "asan"|"ubsan"|"leak"|nil
local function classify(line)
	if line:find("byte(s) leaked", 1, true) or line:find("LeakSanitizer", 1, true) then
		return "leak"
	end
	if line:find("AddressSanitizer:DEADLYSIGNAL", 1, true) then return "asan" end
	if line:find("ERROR: AddressSanitizer", 1, true) then return "asan" end
	if line:find("SUMMARY: AddressSanitizer", 1, true) then return "asan" end
	if line:find("runtime error:", 1, true) then return "ubsan" end
	if line:find("SUMMARY: UndefinedBehaviorSanitizer", 1, true) then return "ubsan" end
	return nil
end

---@param text string
---@return string[]
local function split_lines(text)
	local lines = {}
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		lines[#lines + 1] = (line:gsub("\r$", ""))
	end
	-- the trailing "" produced by the appended newline is not a line
	if #lines > 0 and lines[#lines] == "" then lines[#lines] = nil end
	return lines
end

-- scan(text) -> InstrumentFinding[]
-- Reports are kept verbatim: the excerpt is the raw lines, never a summary of
-- them. Order is the order they appear in QEMU's output.
---@param text string|nil
---@return InstrumentFinding[]
function M.scan(text)
	local findings = {}
	if text == nil or text == "" then return findings end
	local lines = split_lines(text)

	local i = 1
	while i <= #lines do
		local line = lines[i]
		local tool = classify(line)
		if tool then
			local block = {}
			local j

			-- ASan/leak reports are delimited by their SUMMARY line, so take the
			-- whole block verbatim; when no summary arrived (hard crash) fall back
			-- to the shape heuristic below.
			local summary = nil
			if tool == "asan" or tool == "leak" then summary = find_summary(lines, i) end

			if summary ~= nil then
				for k = i, summary do block[#block + 1] = lines[k] end
				j = summary + 1
			else
				block[1] = line
				j = i + 1
				local saw_summary = line:match("^SUMMARY:") ~= nil
				while not saw_summary and j <= #lines do
					local next_line = lines[j]
					if not is_report_body(next_line) then break end
					block[#block + 1] = next_line
					if next_line:match("^SUMMARY:") then saw_summary = true end
					j = j + 1
				end
			end

			findings[#findings + 1] = {
				tool = tool,
				first_line = line,
				excerpt = table.concat(block, "\n"),
				lines = #block,
			}
			i = j
		else
			i = i + 1
		end
	end
	return findings
end

-- --- artifacts root ---------------------------------------------------------

---@param dir string
---@return string
local function marker_path(dir)
	return tostring(makac.fs.path_join(dir, M.MARKER))
end

---@param dir string
local function write_marker(dir)
	makac.fs.write_file(marker_path(dir),
		"# nvme-check instrumentation artifacts root\n" ..
		"# Everything in this directory belongs to an instrumented run and is\n" ..
		"# wiped by the next run. Remove the directory to keep its contents.\n")
end

-- prepare_artifacts(dir) -> absolute path
-- Adoption is explicit: a directory without M.MARKER is refused, a marked
-- directory is emptied (recursively) and re-marked, and a missing directory is
-- created. This is what makes "wiped before a new run" safe.
---@param dir string
---@return string
function M.prepare_artifacts(dir)
	if type(dir) ~= "string" or dir == "" then
		fail("prepare_artifacts: an artifacts directory is required")
	end
	local path = absolute(dir)

	local st = makac.fs.stat(path)
	if st == nil then
		makac.fs.mkdir_p(path)
		write_marker(path)
		return path
	end

	if st.type ~= "dir" then
		fail("artifacts path is not a directory: %s (type: %s); " ..
			"pick a directory (or a new path)", path, st.type)
	end

	if makac.fs.stat(marker_path(path)) == nil then
		fail("refusing to write into %s: no %s marker " ..
			"(pick a new directory or remove it)", path, M.MARKER)
	end

	local handle = makac.fs.open_dir(path)
	for _, entry in ipairs(makac.fs.listdir(path) or {}) do
		handle:remove(entry.name)
	end
	local leftover = makac.fs.listdir(path) or {}
	if #leftover > 0 then
		local names = {}
		for _, entry in ipairs(leftover) do names[#names + 1] = entry.name end
		fail("could not empty artifacts root %s; still present: %s",
			path, table.concat(names, ", "))
	end

	write_marker(path)
	return path
end

-- --- the run record ---------------------------------------------------------

-- begin_run(opts) -> InstrumentRun
-- Starts (or restarts) the one run this process records. Writes selection.txt
-- so the artifacts alone say exactly what was executed.
---@param opts table
---@return InstrumentRun
function M.begin_run(opts)
	assert(type(opts) == "table", "instrument.begin_run: opts table is required")
	local artifacts = opts.artifacts_abs
	if type(artifacts) ~= "string" or artifacts == "" then
		fail("begin_run: opts.artifacts_abs is required")
	end

	local spec
	if type(opts.spec) == "string" then
		spec = M.parse(opts.spec)
	elseif type(opts.spec) == "table" and next(opts.spec) ~= nil then
		spec = opts.spec
	else
		fail("begin_run: opts.spec is required (parsed spec or spec string)")
	end

	local selectors = opts.selectors or {}
	local selection = opts.selection or {}

	run.spec = spec
	run.artifacts = artifacts
	run.where_expr = opts.where_expr
	run.selectors = selectors
	run.selection = selection
	run.cases = {}
	run.findings = {}
	run.qemu = {}
	run.gcda_cleared = {}
	run.gcda_cleared_at = {}
	run.coverage = nil

	makac.fs.mkdir_p(tostring(makac.fs.path_join(artifacts, "cases")))

	local out = {
		"where: " .. (opts.where_expr ~= nil and opts.where_expr ~= "" and opts.where_expr or "(none)"),
		"selectors: " .. (#selectors > 0 and table.concat(selectors, " ") or "(none)"),
	}
	for _, case in ipairs(selection) do out[#out + 1] = case end
	makac.fs.write_file(tostring(makac.fs.path_join(artifacts, "selection.txt")),
		table.concat(out, "\n") .. "\n")

	return run
end

-- sanitise(label): a filesystem-safe, stable file name fragment.
---@param label string
---@return string
local function sanitise(label)
	local s = tostring(label):gsub("[^%w%._-]+", "_"):gsub("_+", "_")
	s = s:gsub("^_+", ""):gsub("_+$", "")
	if s == "" then s = "case" end
	return s
end

---@param finding InstrumentFinding
---@param case_label string
---@return string
local function finding_text(finding, case_label)
	local head = ("%s finding in %s (%d line%s): %s"):format(
		finding.tool, case_label, finding.lines, finding.lines == 1 and "" or "s",
		finding.first_line)
	return head .. "\n" .. finding.excerpt
end

-- The only statuses a case may report; anything else is a driver bug, not a
-- finding, and is refused rather than silently logged.
---@type table<string, boolean>
local STATUSES = {
	pass = true,
	fail = true,
	["sanitizer-crash"] = true,
	timeout = true,
}

-- record(case) -> InstrumentCase
-- Scans the case's QEMU output, appends it to the record, and writes the
-- per-case log. A case with no captured output (qemu_text = nil) is still
-- recorded: "no log available" is data, not a reason to lose the case.
---@param case table
---@return InstrumentCase
function M.record(case)
	assert(type(case) == "table", "instrument.record: case table is required")
	local label = case.label
	if type(label) ~= "string" or label == "" then
		fail("record: case.label is required")
	end
	if run.artifacts == nil then
		fail("record(%s): no run in progress; call begin_run() first", label)
	end

	local findings = case.findings
	if findings == nil then findings = M.scan(case.qemu_text) end

	local status = case.status or "pass"
	if not STATUSES[status] then
		fail("record(%s): unknown status '%s' (expected pass|fail|sanitizer-crash|timeout)",
			label, tostring(status))
	end

	local entry = {
		label = label,
		status = status,
		qemu_text = case.qemu_text,
		guest_stdout = case.guest_stdout,
		guest_stderr = case.guest_stderr,
		err = case.err,
		findings = findings,
	}
	run.cases[#run.cases + 1] = entry

	for _, finding in ipairs(findings) do
		finding.case = label
		run.findings[#run.findings + 1] = finding
	end

	local index = #run.cases
	local log = tostring(makac.fs.path_join(run.artifacts,
		("cases/%03d-%s.log"):format(index, sanitise(label))))

	local out = {
		"label: " .. label,
		"status: " .. entry.status,
		"case: " .. index,
		"findings: " .. #findings,
	}
	if entry.err ~= nil then out[#out + 1] = "err: " .. tostring(entry.err) end

	out[#out + 1] = ""
	out[#out + 1] = "## findings"
	if #findings == 0 then
		out[#out + 1] = "(none)"
	else
		for i, finding in ipairs(findings) do
			out[#out + 1] = ("[%d] "):format(i) .. finding_text(finding, label)
		end
	end

	out[#out + 1] = ""
	out[#out + 1] = "## qemu output"
	if entry.qemu_text == nil then
		out[#out + 1] = "(no QEMU output captured)"
	else
		local text = entry.qemu_text
		if text == "" then
			out[#out + 1] = "(empty)"
		else
			out[#out + 1] = text:gsub("\n$", "")
		end
	end

	if entry.guest_stdout ~= nil then
		out[#out + 1] = ""
		out[#out + 1] = "## guest stdout"
		out[#out + 1] = entry.guest_stdout:gsub("\n$", "")
	end
	if entry.guest_stderr ~= nil then
		out[#out + 1] = ""
		out[#out + 1] = "## guest stderr"
		out[#out + 1] = entry.guest_stderr:gsub("\n$", "")
	end

	makac.fs.write_file(log, table.concat(out, "\n") .. "\n")
	entry.log = log
	return entry
end

-- state() -> InstrumentRun
-- The live record: the reporter reads it, and later tasks may add fields to it.
---@return InstrumentRun
function M.state()
	return run
end

-- qemu_record(arch, probe) — remember which binary was exercised per arch, for
-- the report's revision table.
---@param arch string
---@param probe InstrumentProbe
function M.qemu_record(arch, probe)
	assert(type(arch) == "string" and arch ~= "",
		"instrument.qemu_record: arch is required")
	assert(type(probe) == "table" and probe.path ~= nil,
		"instrument.qemu_record: probe result is required")
	run.qemu[arch] = probe
end

-- --- coverage housekeeping --------------------------------------------------

-- clean_gcda(build_dir) -> count removed
-- Recursively delete every `*.gcda` under `build_dir` (never outside it: only
-- lstat-directories are descended, so symlinks cannot escape). gcov counters
-- accumulate across runs and this tree has no `ninja clean-gcda`, so the harness
-- clears them itself before a coverage run.
---@param build_dir string
---@return integer
function M.clean_gcda(build_dir)
	if type(build_dir) ~= "string" or build_dir == "" then
		fail("clean_gcda: a build directory is required")
	end
	local root = absolute(build_dir)
	if not is_dir(root) then
		fail("clean_gcda: not a directory: %s", root)
	end

	local removed = 0
	---@param dir string
	local function walk(dir)
		local entries = makac.fs.listdir(dir)
		if entries == nil then return end
		local handle = makac.fs.open_dir(dir)
		for _, entry in ipairs(entries) do
			local child = tostring(makac.fs.path_join(dir, entry.name))
			local st = makac.fs.stat(child)
			if st ~= nil and st.type == "dir" then
				walk(child)
			elseif entry.name:sub(-5) == ".gcda" then
				handle:remove(entry.name)
				removed = removed + 1
			end
		end
	end
	walk(root)
	return removed
end

-- --- coverage ----------------------------------------------------------------
--
-- `hw/nvme` coverage comes from gcovr's own JSON: this revision's meson has
-- `-Db_coverage=true` but no `coverage-*` ninja targets (they only exist when
-- gcovr was on PATH at configure time, logs/task01.notes.md §5), so the harness
-- runs gcovr itself. That also makes the numbers independent of how the
-- developer happened to configure QEMU.
--
-- Facts the invocation depends on (measured, logs/task01.notes.md §6):
--
--   * `.gcda` land in the build dir next to the objects, and the source name
--     recorded in them is relative to the build dir (`../hw/nvme/ctrl.c`), so
--     gcov must run with cwd = build dir.
--   * gcovr's `--filter` is applied relative to its scan root (the build dir),
--     not to `--root`; `--root <source tree>` is what turns the recorded
--     `../hw/nvme/…` paths into the reported `hw/nvme/…` names. The filter
--     that selects them is `.*/hw/nvme/.*` (verified against gcovr 8.4 output).
--   * Counters accumulate across runs and there is no `ninja clean-gcda`, hence
--     `M.clean_gcda` at probe time (recorded in `gcda_cleared`/`_at`).

-- gcovr's JSON (format 0.14) carries no totals: they are summed here from the
-- per-file entries, skipping anything gcovr marked as excluded.
---@param v any
---@return boolean
local function excluded(v)
	return v ~= nil and v["gcovr/excluded"] == true
end

-- pct(covered, total) -> number|nil (nil when the metric does not exist)
---@param covered integer
---@param total integer
---@return number|nil
local function pct(covered, total)
	if total <= 0 then return nil end
	return 100 * covered / total
end

-- metric(covered, total) -> { covered, total, pct }
---@param covered integer
---@param total integer
---@return { covered: integer, total: integer, pct: number|nil }
local function metric(covered, total)
	return { covered = covered, total = total, pct = pct(covered, total) }
end

-- hw_nvme_gcno(build_dir) -> boolean
-- Does this build dir hold object metadata for `hw/nvme` at all? If it does and
-- gcovr still reports nothing, the filter/root combination is wrong and the
-- harness must say so instead of reporting 0 %.
---@param build_dir string
---@return boolean
local function hw_nvme_gcno(build_dir)
	for _, entry in ipairs(makac.fs.listdir(build_dir) or {}) do
		if entry.is_dir and entry.name:sub(-4) == ".a.p" then
			local probe = tostring(makac.fs.path_join(build_dir,
				entry.name .. "/hw_nvme_ctrl.c.gcno"))
			if makac.fs.stat(probe) ~= nil then return true end
		end
	end
	return false
end

-- source_root_of(build_dir) -> string|nil
-- meson out-of-tree builds sit inside the source tree (build-*/ next to
-- hw/nvme/); an in-tree build would be the source tree itself. The marker is
-- `hw/nvme/meson.build`, which both the upstream layout (hw/nvme/ctrl.c,
-- dif.c, ...) and trees that split hw/nvme into subdirectories (core/, prod/,
-- test/) carry. A guess here would silently mis-scope the report.
---@param build_dir string
---@return string|nil
local function source_root_of(build_dir)
	for _, candidate in ipairs({ parent_dir(build_dir), build_dir }) do
		if candidate ~= nil and makac.fs.stat(tostring(
			makac.fs.path_join(candidate, "hw/nvme/meson.build"))) ~= nil then
			return candidate
		end
	end
	return nil
end

-- coverage_build() -> { arch, probe, others }
-- The run may have probed several gcov binaries (amd64 and s390x): the numbers
-- describe one build dir, so prefer amd64 (the lane these runs use) and report
-- which other dirs were left out.
---@return { arch: string, probe: InstrumentProbe, others: string[] }|nil
local function coverage_build()
	local candidates = {}
	for arch, probe in pairs(run.qemu) do
		if probe.symbols ~= nil and probe.symbols.gcov then
			candidates[#candidates + 1] = { arch = arch, probe = probe }
		end
	end
	if #candidates == 0 then return nil end
	table.sort(candidates, function(a, b)
		if (a.arch == "amd64") ~= (b.arch == "amd64") then return a.arch == "amd64" end
		return a.arch < b.arch
	end)
	local chosen = candidates[1]
	local others = {}
	for i = 2, #candidates do
		others[#others + 1] = ("%s (%s)"):format(candidates[i].arch,
			candidates[i].probe.build_dir)
	end
	return { arch = chosen.arch, probe = chosen.probe, others = others }
end

-- parse_gcovr_json(text) -> summary|nil, err
---@param text string
---@return table|nil, string|nil
local function parse_gcovr_json(text)
	local ok, data = pcall(makac.json.loads, text)
	if not ok or type(data) ~= "table" then
		return nil, "gcovr's JSON could not be parsed: " .. tostring(data)
	end
	if type(data.files) ~= "table" then
		return nil, "gcovr's JSON has no 'files' list (format " ..
			tostring(data["gcovr/format_version"] or "?") .. ")"
	end

	local files = {}
	local line_c, line_t = 0, 0
	local func_c, func_t = 0, 0
	local branch_c, branch_t = 0, 0

	for _, file in ipairs(data.files) do
		local fl_c, fl_t = 0, 0
		local fb_c, fb_t = 0, 0
		for _, line in ipairs(file.lines or {}) do
			if not excluded(line) then
				fl_t = fl_t + 1
				if (line.count or 0) > 0 then fl_c = fl_c + 1 end
				for _, branch in ipairs(line.branches or {}) do
					if not excluded(branch) then
						fb_t = fb_t + 1
						if (branch.count or 0) > 0 then fb_c = fb_c + 1 end
					end
				end
			end
		end

		local ff_c, ff_t, ff_none = 0, 0, {}
		for _, fn in ipairs(file.functions or {}) do
			if not excluded(fn) then
				ff_t = ff_t + 1
				if (fn.execution_count or 0) > 0 then ff_c = ff_c + 1
				else ff_none[#ff_none + 1] = fn.demangled_name or fn.name or "?" end
			end
		end
		table.sort(ff_none)

		files[#files + 1] = {
			name = file.file,
			lines_pct = pct(fl_c, fl_t),
			functions_pct = pct(ff_c, ff_t),
			branches_pct = pct(fb_c, fb_t),
			covered_lines = fl_c,
			total_lines = fl_t,
			uncovered_lines = fl_t - fl_c,
			covered_functions = ff_c,
			total_functions = ff_t,
			uncovered_functions = #ff_none,
			uncovered_function_names = ff_none,
		}
		line_c, line_t = line_c + fl_c, line_t + fl_t
		func_c, func_t = func_c + ff_c, func_t + ff_t
		branch_c, branch_t = branch_c + fb_c, branch_t + fb_t
	end

	table.sort(files, function(a, b)
		if a.uncovered_lines ~= b.uncovered_lines then
			return a.uncovered_lines > b.uncovered_lines
		end
		return a.name < b.name
	end)

	return {
		totals = {
			line = metric(line_c, line_t),
			["function"] = metric(func_c, func_t),
			branch = metric(branch_c, branch_t),
		},
		files = files,
	}
end

-- coverage(opts) -> CoverageSummary | { err, build_dir?, source_root? }
-- Runs gcovr once over the gcov-probed build dir of this run and records the
-- result in the run (the reporter reads `state().coverage`). Failures are
-- values, not errors: a missing gcovr or a version mismatch must not abort the
-- suite — the report says coverage failed and why, and the exit code stays as
-- the sanitizer findings decided it.
---@param opts? { artifacts?: string }
---@return table
function M.coverage(opts)
	opts = opts or {}
	if run.spec == nil then
		fail("coverage() called before begin_run()")
	end
	local artifacts = opts.artifacts or run.artifacts
	if artifacts == nil then
		fail("coverage(): the run has no artifacts root")
	end

	local function give_up(summary)
		run.coverage = summary
		return summary
	end

	local chosen = coverage_build()
	if chosen == nil then
		return give_up({ err = "no gcov-instrumented QEMU binary took part in this run;"
			.. " coverage needs a config.*.lua pointing at a -Db_coverage=true build" })
	end

	local build_dir = chosen.probe.build_dir
	local source_root = source_root_of(build_dir)
	if source_root == nil then
		return give_up({
			build_dir = build_dir,
			err = ("cannot find the QEMU source tree for build dir %s (looked for"
				.. " %s/hw/nvme/meson.build and %s/hw/nvme/meson.build): gcovr needs"
				.. " --root to turn gcov's build-relative source names into hw/nvme"
				.. " paths")
				:format(build_dir, tostring(parent_dir(build_dir)), build_dir),
		})
	end

	local json_path = tostring(makac.fs.path_join(artifacts, "coverage.json"))
	local txt_path = tostring(makac.fs.path_join(artifacts, "coverage.txt"))
	local argv = {
		"gcovr",
		"--root", source_root,
		"--object-directory", build_dir,
		"--filter", ".*/hw/nvme/.*",
		"--json", json_path,
		"--txt", txt_path,
	}

	-- gcov records source names relative to the build dir, so cwd = build dir.
	local ok, res = pcall(makac.exec, argv, { chdir = build_dir, timeout_s = 600 })
	if not ok then
		return give_up({ build_dir = build_dir, source_root = source_root,
			err = "cannot run gcovr: " .. tostring(res) .. " (is gcovr on PATH?)" })
	end
	if res.code ~= 0 then
		local stderr = (res.stderr or ""):gsub("%s+$", "")
		return give_up({ build_dir = build_dir, source_root = source_root,
			err = ("gcovr failed (exit %d): %s"):format(res.code,
				stderr ~= "" and stderr or "(no stderr)") })
	end

	local text = makac.fs.read_file(json_path)
	if text == nil then
		return give_up({ build_dir = build_dir, source_root = source_root,
			err = "gcovr reported success but wrote no JSON at " .. json_path })
	end
	local summary, parse_err = parse_gcovr_json(text)
	if summary == nil then
		return give_up({ build_dir = build_dir, source_root = source_root,
			err = parse_err })
	end
	if #summary.files == 0 then
		local why
		if hw_nvme_gcno(build_dir) then
			why = ("gcovr reported no hw/nvme files although %s holds .gcno files for"
				.. " them: the filter/root combination is wrong (root %s, filter '%s')")
				:format(build_dir, source_root, ".*/hw/nvme/.*")
		else
			why = ("gcovr reported no hw/nvme files and %s holds no hw/nvme .gcno"
				.. " files: this build dir has no coverage data (was it configured"
				.. " with -Db_coverage=true?)"):format(build_dir)
		end
		return give_up({ build_dir = build_dir, source_root = source_root, err = why })
	end

	summary.json_path = json_path
	summary.txt_path = makac.fs.stat(txt_path) ~= nil and txt_path or nil
	summary.build_dir = build_dir
	summary.source_root = source_root
	summary.arch = chosen.arch
	summary.other_build_dirs = chosen.others
	summary.gcda_cleared = run.gcda_cleared[build_dir]
	summary.gcda_cleared_at = run.gcda_cleared_at[build_dir]
	summary.argv = argv
	return give_up(summary)
end

-- metric_text(name, m) -> "line 12.3 % (4/32)" / "branch n/a"
---@param name string
---@param m { covered: integer, total: integer, pct: number|nil }
---@return string
local function metric_text(name, m)
	if m.pct == nil then return name .. " n/a" end
	return ("%s %.1f %% (%d/%d)"):format(name, m.pct, m.covered, m.total)
end

-- coverage_text(summary) -> one line for the runner (summary or failure)
---@param summary table
---@return string
function M.coverage_text(summary)
	if summary.err ~= nil then
		return "failed: " .. tostring(summary.err)
	end
	local t = summary.totals
	return table.concat({
		metric_text("line", t.line),
		metric_text("function", t["function"]),
		metric_text("branch", t.branch),
	}, ", ")
end

-- Publish under the canonical name as well, so a later
-- require('pkgs/nvmecheck/instrument') (the runner, the reporter) gets this
-- very instance even when a driver's './instrument' loaded it first.
package.loaded[CANONICAL] = M

return M