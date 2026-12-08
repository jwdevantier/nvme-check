#!/usr/bin/env makac
-- nvme-check — front-end test runner for the test suites.
--
-- Discovers tests/<suite>/workflow.lua, loads each suite's DECLARATION
-- (`return { uses?, tests = {...} }` — a test is a step-spec the harness
-- knows four things about: name/uses/tags/params; the driver must be named by
-- the test or the suite; see
-- tmp-decomplect-vfio-and-tests.md), expands each test's top-level `params`
-- into concrete test-cases (lib/params.lua), selects them in one pass across
-- the union of suites, then executes each test-case as a makac step:
-- `res.err` is a FAIL, anything else a PASS.
--
-- Tag selection: -w/--where takes a pytest-style boolean expression
-- (testlib/lib/tagexpr.lua); the suite, the test name and the concrete
-- test-case label (`inspect[arch=s390x]`) are implicit tags, next to a test's
-- own tags and one `key=value` tag per parameter. There is no separate way to
-- pick an architecture: `-w 'arch=s390x'` is it.
--
-- Usage:
--   ./nvme-check.lua [--help]
--   ./nvme-check.lua [suite...] [-c file] [-w expr] [-l]
--   ./nvme-check.lua --testsdir DIR [suite...] [-w expr]     suites outside tests/
--   ./nvme-check.lua [suite...] [-c file] [-w expr] \
--       --instrument asan,ubsan,gcov --artifacts dir
--   ./nvme-check.lua gc [--retain-days N] [--dry-run]
--
--   suite               one or more suites (default: all of tests/*)
--   -c, --config file   per-machine config file (default: config.user.lua;
--                       env: NVME_CONFIG; see config.user.sample.lua)
--   -w, --where expr    boolean tag expression, pytest -m style
--   -l, --list          list the selected test-cases, run nothing
--   --instrument SPEC   check an instrumented QEMU build (comma list of
--                       asan, ubsan, gcov); the binary is probed, never
--                       built
--   --artifacts DIR     artifacts root for an instrumented run (required
--                       with --instrument); see USAGE
--   -h, --help          this text
--
--   gc                  delete cached VM state not used recently (a command,
--                       not a selector; never boots anything, never needs
--                       QEMU) -- see `gc --help`
--
-- Examples:
--   ./nvme-check.lua
--   ./nvme-check.lua tp4176 -w 'arch=s390x'
--   ./nvme-check.lua 'nvme14m:inspect[arch=s390x]'
--   ./nvme-check.lua tp4176:identify        (every test-case of one test)
--   ./nvme-check.lua --where "fast and not slow"
--   ./nvme-check.lua -c ci.lua --where "(aer or feature) and arch=amd64"
--   ./nvme-check.lua tp4176 -w aer --list

-- Apply -c/--config before any configuration is read. Package users share
-- this canonical module, and arch QEMU paths are resolved lazily.
local config = require("pkgs/nvmecheck/config")
local instrument = require("pkgs/nvmecheck/instrument")
local instrument_report = require("pkgs/nvmecheck/instrument_report")

-- die(msg) — a usage/refusal error: one actionable line on stderr, exit 1.
-- Not for test failures (those go through the summary) or a bad tag
-- expression (that stays exit 2, see below).
---@param msg string
local function die(msg)
	io.stderr:write("nvme-check: " .. msg .. "\n")
	os.exit(1)
end

local USAGE = [=[
usage: nvme-check.lua [SUITE...] [-c FILE] [-w EXPR] [-l]
       nvme-check.lua --testsdir DIR [SUITE...] [-w EXPR] [-l]
       nvme-check.lua [SUITE...] --instrument SPEC --artifacts DIR
       nvme-check.lua gc [--retain-days N] [--dry-run]
       nvme-check.lua --help

  A suite is a directory under tests/ (or under a --testsdir root). A selector names a suite
  (`nvme14m`), one test in it (`tp4176:aer`, all of its test-cases) or one
  exact test-case (`tp4176:aer[arch=s390x]`, quote it — `[` and `]` are
  shell globs). Several selectors may be given; the default is every suite.

  Examples:
    ./nvme-check.lua                           every suite, every test-case
    ./nvme-check.lua nvme14m                   one suite
    ./nvme-check.lua tp4176:aer                one test: all its test-cases
    ./nvme-check.lua 'tp4176:aer[arch=s390x]'  one exact test-case
    ./nvme-check.lua --list -w 'fast'          list matches; run nothing

  Query: -w takes a pytest -m style boolean expression over tags. Every
  test-case is tagged with its suite (`nvme14m`), its test name (`aer`),
  its full name (`aer[arch=s390x]`), its declared tags (`fast`,
  `destructive`) and one `key=value` per parameter. Matching is exact:
    -w 'aer'                               a test: both of its test-cases
    -w 'fast and not qtest'                two tags
    -w 'arch=s390x'                        a parameter
    -w '(aer or feature) and arch=amd64'   parentheses group

  -c, --config FILE per-machine config (default: config.user.lua;
                    env: NVME_CONFIG; see config.user.sample.lua)
  -w, --where EXPR  tag expression, pytest -m style (see Query above)
  -l, --list        print the selected test-cases and tags; run nothing
  --testsdir DIR     a directory holding suites (DIR/<name>/workflow.lua) in
                    place of tests/; repeatable. Relative to the cwd. A SUITE
                    named on the command line is looked up there as well as in
                    tests/; with no SUITE, only the --testsdir suites run. The
                    suite's programs build from that directory (its common.zig,
                    if any, is the program's "common")
  -h, --help        this text

  Instrumentation (--instrument) checks a QEMU build you already built: it
  asserts the binary carries the requested instrumentation, runs the selection
  unchanged, collects QEMU's own stderr, and writes a report. It never builds
  QEMU; the binary comes from the config (-c).

  --instrument SPEC what the configured QEMU binary must carry: a
                    comma-separated list of asan, ubsan, gcov. The binary is
                    probed (symbol scan, plus `--version`) and the run is
                    refused, naming the binary and the capability it lacks,
                    when one is missing. There is no silent fallback and no
                    silent "no data".
  --artifacts DIR   where this run writes its artifacts: report.md, one log
                    per test-case (with the raw QEMU output), selection.txt
                    and, for gcov, coverage.json. Required with --instrument.
                    DIR must be new, or an instrumentation root nvme-check
                    wrote before (marked with .nvme-check-instrument-root):
                    a marked root is emptied before the run, any other
                    directory — and a plain file — is refused.

  A sanitizer finding never aborts the suite: QEMU's stderr is collected and
  scanned, findings are logged and reported, the remaining test-cases still
  run, and the process exits 1 at the end, after report.md is written. Leak
  output is informational and never fails a run.

  ASAN_OPTIONS and UBSAN_OPTIONS are read from the environment (the harness
  spawns QEMU, so these are the values in force); ASAN_OPTIONS=detect_leaks=0
  is the recommended value. UBSAN is recover-mode: it reports and keeps going.

  Examples:
    ASAN_OPTIONS=detect_leaks=0 ./nvme-check.lua -c config.qemu.asan.lua \
        --instrument asan,ubsan --artifacts logs/instrumented/asan \
        nvme14m -w 'arch=amd64'
    ./nvme-check.lua -c config.qemu.gcov.lua --instrument gcov \
        --artifacts logs/instrumented/gcov nvme14m -w 'arch=amd64'

  gc deletes cached VM state images that have not been used for N days
  (default 7). A state is regenerated on the next run that needs it, so a
  deletion costs one slow boot, never correctness. Requires that no VM is
  running. Deleting the state a current run needs is harmless, just slower.

  documentation: https://jwdevantier.github.io/nvme-check/
                 see "Selecting tests" in the user guide for -w syntax

  Exit status: 0 when every selected test-case passed; 1 on a failed
  test-case, a sanitizer finding, a refused instrumentation request, or a
  usage error; 2 on a malformed -w expression.
]=]

-- `gc` is a command, not a selector, and it needs neither a config file nor
-- any suite. Handle it first so a suite can never be mistaken for it.
if arg[1] == "gc" then
	-- gc deletes cached VM state and never starts QEMU, so there is nothing to
	-- instrument and no artifacts root to own. This block runs before
	-- parse_args, so reject the flag here rather than as "unknown flag".
	for _, a in ipairs(arg) do
		if a == "--instrument" or a:match("^%-%-instrument=") then
			die("gc and --instrument do not combine: gc never runs QEMU "
				.. "(drop --instrument/--artifacts)")
		end
	end
	local retain_days, dry_run = 7, false
	local i = 2
	while i <= #arg do
		local flag, inline = arg[i]:match("^(%-%-[%a%-]+)=?(.*)$")
		assert(flag, ("gc: unexpected argument %q"):format(arg[i]))
		if inline == "" then inline = nil end
		local function value()
			if inline == nil then i = i + 1; inline = arg[i] end
			assert(inline, flag .. " requires a value")
			return inline
		end
		if flag == "--retain-days" then
			retain_days = tonumber(value())
			assert(retain_days and retain_days > 0 and retain_days % 1 == 0,
				"--retain-days must be a positive whole number of days")
		elseif flag == "--dry-run" then
			dry_run = true
		elseif flag == "-h" or flag == "--help" then
			io.write("usage: nvme-check.lua gc [--retain-days N] [--dry-run]\n\n"
				.. "  --retain-days N  keep state used within N days (default 7)\n"
				.. "  --dry-run        print what would be deleted; delete nothing\n")
			os.exit(0)
		else
			error(("gc: unknown flag %q"):format(arg[i]), 0)
		end
		i = i + 1
	end
	require("pkgs/nvmecheck/arch").gc({ retain_days = retain_days, dry_run = dry_run })
	os.exit(0)
end

-- --- tiny arg parser ------------------------------------------------------

---@param argv string[]
---@return { suites: string[], test_names: string[], test_reqs: { suite: string, name: string }[], positional: string[], sel: Selection, config_path: string?, instrument: string?, artifacts: string? }
local function parse_args(argv)
	local sel = {} ---@type Selection
	local suites = {}
	local test_names = {}   -- test names folded into the where expression
	local test_reqs = {}    -- {suite, name} pairs, for typo validation
	local positional = {}   -- the raw selectors, verbatim, in command-line order
	local config_path = nil
	local instrument_spec = nil
	local artifacts = nil
	local testdirs = {}   -- --testsdir roots, in command-line order
	local i = 1
	while i <= #argv do
		local a = argv[i]
		local flag, inline = a:match("^(%-[%-%a]+)=?(.*)$")
		if flag then
			if inline == "" then inline = nil end
			-- value-taking flags consume the next arg when no --flag=value form
			local function value()
				if inline == nil then i = i + 1; inline = argv[i] end
				assert(inline, flag .. " requires a value")
				return inline
			end
			if flag == "-h" or flag == "--help" then
				io.write(USAGE)
				os.exit(0)
			elseif flag == "-l" or flag == "--list" then
				sel.list = true
			elseif flag == "-w" or flag == "--where" then
				sel.where = value()
			elseif flag == "-c" or flag == "--config" then
				config_path = value()
			elseif flag == "--instrument" then
				instrument_spec = value()
			elseif flag == "--artifacts" then
				artifacts = value()
			elseif flag == "--testsdir" then
				testdirs[#testdirs + 1] = value()
			else
				error(("unknown flag: %s\n%s"):format(a, USAGE), 0)
			end
		else
			positional[#positional + 1] = a
			-- positional: suite, or suite:test (the name becomes a where
			-- filter, so it may be a base name or one concrete test-case label;
			-- the pair is validated after suites are loaded)
			local s, t = a:match("^([^:]+):([^:]+)$")
			if s then
				suites[#suites + 1] = s
				test_names[#test_names + 1] = t
				test_reqs[#test_reqs + 1] = { suite = s, name = t }
			else
				suites[#suites + 1] = a
			end
		end
		i = i + 1
	end
	return { suites = suites, test_names = test_names, test_reqs = test_reqs,
		positional = positional, sel = sel, config_path = config_path,
		testdirs = testdirs,
		instrument = instrument_spec, artifacts = artifacts }
end

-- --- suite discovery --------------------------------------------------------

-- suites_under(root) -> { name = dir }: every directory directly under
-- `root` that holds a workflow.lua, keyed by directory name.
---@param root string absolute directory
---@return table<string, string>
local function suites_under(root)
	local entries, err = makac.fs.listdir(root)
	assert(entries, ("cannot read %s: %s"):format(root, tostring(err)))
	local found = {}
	for _, e in ipairs(entries) do
		local dir = root .. "/" .. e.name
		if e.is_dir and makac.fs.stat(dir .. "/workflow.lua") then
			found[e.name] = dir
		end
	end
	return found
end

-- absolute(path): --testsdir values are relative to the cwd, not the script.
---@param path string
---@return string
local function absolute(path)
	if path:sub(1, 1) == "/" then return path end
	return tostring(makac.fs.cwd():path()) .. "/" .. path
end

-- discover_suites(extra_roots) -> { name = dir }: the in-tree suites under
-- tests/ (the default root) plus every --testsdir root's. A name occurring twice is an error: the
-- positional grammar addresses suites by name alone.
---@param extra_roots string[]
---@return table<string, string>
local function discover_suites(extra_roots)
	local suites = suites_under(SCRIPT_DIR .. "/tests")
	for _, root in ipairs(extra_roots) do
		for name, dir in pairs(suites_under(absolute(root))) do
			assert(suites[name] == nil,
				("suite name '%s' occurs twice (%s and %s): rename one")
					:format(name, suites[name], dir))
			suites[name] = dir
		end
	end
	return suites
end

-- --- main -------------------------------------------------------------------

local parsed = parse_args(arg)

-- --- instrumentation flags --------------------------------------------------
-- Validate the flag combinations before anything is read, wiped or probed: a
-- typo must never cost a previous run's artifacts.
local instrument_spec ---@type table<string, boolean>|nil
if parsed.instrument ~= nil and parsed.artifacts == nil then
	die("--instrument requires --artifacts DIR (where the run writes its report"
		.. " and per-case logs)")
end
if parsed.artifacts ~= nil and parsed.instrument == nil then
	die("--artifacts is only meaningful with --instrument SPEC (nothing else"
		.. " writes artifacts)")
end
if parsed.instrument ~= nil then
	if parsed.sel.list then
		die("--instrument cannot be combined with --list: a listing runs"
			.. " nothing to instrument")
	end
	local ok, spec_or_err = pcall(instrument.parse, parsed.instrument)
	if not ok then die(tostring(spec_or_err)) end
	instrument_spec = spec_or_err
end

if parsed.config_path then config.set_path(parsed.config_path) end

-- positional suite and suite:test args are implicit selection tags: fold them
-- into the where expression (and-ed with any -w the user gave). The test part
-- may be a base name (every test-case of that test) or a concrete test-case
-- label — the
-- lexer accepts the brackets and commas, so 'inspect[arch=s390x]' goes through
-- verbatim.
local filters = {}
if #parsed.suites > 0 then
	filters[#filters + 1] = "(" .. table.concat(parsed.suites, " or ") .. ")"
end
if #parsed.test_names > 0 then
	filters[#filters + 1] = "(" .. table.concat(parsed.test_names, " or ") .. ")"
end
if #filters > 0 then
	local folded = table.concat(filters, " and ")
	if parsed.sel.where then
		parsed.sel.where = "(" .. parsed.sel.where .. ") and " .. folded
	else
		parsed.sel.where = folded
	end
end

-- now that the config file choice is settled, load the harness modules (no
-- QEMU paths are resolved at load time any more; parameter keys are opaque to
-- the runner, so it never learns which one, if any, is an architecture)
local selection = require("pkgs/nvmecheck/selection")
local params = require("pkgs/nvmecheck/params")
local tagexpr = require("pkgs/nvmecheck/tagexpr")

-- validate the --where expression up front: a typo must fail in milliseconds,
-- not after the first VM boots
if parsed.sel.where then
	local pred, err = tagexpr.compile(parsed.sel.where)
	if not pred then
		io.stderr:write(tagexpr.explain(parsed.sel.where, err) .. "\n")
		os.exit(2)
	end
end
local available = discover_suites(parsed.testdirs)

-- collection is global: every suite is loaded, so `--list` always reports the
-- complete concrete universe and "skipped" counts exactly the test-cases the
-- tag expression rejected — including the test-cases a positional suite/test
-- filter left out. An unknown suite is still a hard error.
local names = {}
for name in pairs(available) do names[#names + 1] = name end
table.sort(names)
for _, suite in ipairs(parsed.suites) do
	if not available[suite] then
		error(("unknown suite '%s' (available: %s)")
			:format(suite, table.concat(names, ", ")), 0)
	end
end
-- No positional name: every suite of the roots given, or of tests/ when none.
local suites = parsed.suites
if #suites == 0 then
	if #parsed.testdirs > 0 then
		suites = {}
		for name in pairs(available) do
			-- only the --testsdir roots' suites, not tests/'s
			local in_tree = available[name] == SCRIPT_DIR .. "/tests/" .. name
			if not in_tree then suites[#suites + 1] = name end
		end
		table.sort(suites)
	else
		suites = names
	end
end

-- --- loading suite declarations --------------------------------------------

-- load_suite(suite) -> TestDef[]: dofile the workflow's declaration, stamp
-- each test with its suite and resolve its driver (per-test `uses`, then the
-- suite default; a test with neither is an error — there is no default
-- driver).
---@param suite string
---@return TestDef[]
local function load_suite(suite, dir)
	local path = dir .. "/workflow.lua"
	local def = dofile(path)
	assert(type(def) == "table" and type(def.tests) == "table",
		("%s must return { uses?, tests = {...} }"):format(path))
	local tests = {}
	for i, t in ipairs(def.tests) do
		assert(type(t) == "table" and type(t.name) == "string",
			("%s: test #%d needs a name"):format(path, i))
		assert(type(t.with or {}) == "table",
			("%s: test '%s': 'with' must be a table"):format(path, t.name))
		assert(t.uses or def.uses,
			("%s: test '%s' names no driver (set 'uses' on the test or the suite)"):format(path, t.name))
		tests[#tests + 1] = {
			name = t.name,
			uses = t.uses or def.uses,
			suite = suite,
			dir = dir,
			params = t.params,
			with = t.with or {},
		}
	end
	return tests
end

local all_tests = {} ---@type TestDef[]
local load_failed = {}
for _, suite in ipairs(suites) do
	local ok, res = pcall(load_suite, suite, available[suite])
	if ok then
		for _, t in ipairs(res) do all_tests[#all_tests + 1] = t end
	else
		load_failed[#load_failed + 1] = { suite = suite, err = tostring(res) }
	end
end
if #load_failed > 0 then
	for _, f in ipairs(load_failed) do
		print(("workflow %s failed to load: %s"):format(f.suite, f.err))
	end
	error("nvme-check: failures", 0)
end

-- Expand every declaration into concrete test-cases (one per params entry;
-- one unparameterized test-case when params is absent). A malformed
-- declaration is a user-facing load error naming the suite and test.
local cases = params.expand_all(all_tests)

-- suite:test typo check: an explicitly named test that does not exist should
-- fail loudly, not silently select nothing (unlike -w, where an unknown tag
-- legitimately matches nothing). The request may name a test (all its
-- test-cases) or one concrete test-case label, e.g. 'inspect[arch=s390x]'.
for _, req in ipairs(parsed.test_reqs) do
	local found, avail, seen = false, {}, {}
	for _, c in ipairs(cases) do
		if c.suite == req.suite then
			if not seen[c.name] then
				seen[c.name] = true
				avail[#avail + 1] = c.name
			end
			if c.name == req.name or c.label == req.name then found = true end
		end
	end
	if not found then
		table.sort(avail)
		error(("unknown test '%s' in suite '%s' (available: %s; a concrete "
			.. "test-case name such as 'inspect[arch=s390x]' works too)")
			:format(req.name, req.suite, table.concat(avail, ", ")), 0)
	end
end

-- --- one selection pass over the union of all suites ------------------------

local selected, skipped = selection.expand(cases, parsed.sel)

if parsed.sel.list then
	for _, c in ipairs(selected) do
		print(("  %-48s %s"):format(c.suite .. ":" .. c.label, table.concat(c.tags, ",")))
	end
	print(("\n%d selected, %d skipped"):format(#selected, skipped))
	os.exit(0)
end

-- --- execute: one step per concrete test-case -------------------------------
--
-- Parameters are opaque to the runner, so it cannot know which one, if any, is
-- an architecture: there was deliberately no up-front "is this arch
-- configured?" check before selection. Each driver reports a missing QEMU
-- binary itself, when it interprets the parameter it cares about.

-- Instrumentation: prepare the artifacts root and open the run record only now
-- that the selection succeeded and every flag combination was validated. The
-- capability probe happens inside the drivers, the only place that knows which
-- QEMU binary an arch resolves to (it is a config concern, not a runner one).
local artifacts_dir = nil ---@type string?
if instrument_spec ~= nil then
	artifacts_dir = instrument.prepare_artifacts(parsed.artifacts)
	local labels = {}
	for _, c in ipairs(selected) do labels[#labels + 1] = c.suite .. ":" .. c.label end
	instrument.begin_run({
		artifacts_abs = artifacts_dir,
		spec = instrument_spec,
		where_expr = parsed.sel.where,
		selectors = parsed.positional,
		selection = labels,
	})
	print(("\ninstrument: %s -> %s"):format(parsed.instrument, artifacts_dir))
end

local failures = {}
for _, c in ipairs(selected) do
	local label = c.suite .. ":" .. c.label
	print(("\n=== %s ==="):format(label))

	-- with is driver-owned; the runner injects only params/suite/name/case
	local with = {}
	for k, v in pairs(c.with) do with[k] = v end
	local cparams = {}
	for k, v in pairs(c.params) do cparams[k] = v end
	with.params = cparams
	with.suite = c.suite
	with.suite_dir = c.dir
	with.name = c.name
	with.case = c.label

	local ok, res = pcall(step, { name = label, uses = c.uses, with = with })
	-- NB: not `ok and res.err or tostring(res)` — a nil res.err must stay nil
	local err
	if ok then err = res and res.err else err = tostring(res) end

	-- Drivers record their own case (with the QEMU output they captured). When
	-- one returned without recording — it failed before it could — the runner
	-- records what it knows, so the report's case table always matches what ran.
	if instrument_spec ~= nil then
		local recorded = false
		for _, rec in ipairs(instrument.state().cases) do
			if rec.label == label then recorded = true; break end
		end
		if not recorded then
			instrument.record({
				label = label,
				status = err == nil and "pass" or "fail",
				err = err,
			})
		end
	end

	if err == nil then
		print(("  PASS %s"):format(label))
	else
		-- concise here; the full err (which for qemu-vfio embeds the
		-- guest's whole stdout/stderr) is printed once in the global summary
		print(("  FAIL %s"):format(label))
		failures[#failures + 1] = { name = label, err = tostring(err) }
	end
end

print(("\n%d ran, %d skipped, %d failed"):format(#selected, skipped, #failures))
if #failures > 0 then
	for _, f in ipairs(failures) do
		print(("  FAIL %s: %s"):format(f.name, f.err))
	end
end

-- Instrumentation results: one line per finding (the per-case log holds the
-- full output), then coverage (once, after every QEMU instance is gone so the
-- counters are complete), then the report. A finding never aborted anything;
-- the exit code is decided here, after report.md exists.
local sanitizer_failures, report_path = 0, nil
if instrument_spec ~= nil then
	local state = instrument.state()
	if #state.findings > 0 then
		print("\nsanitizer findings:")
		for _, finding in ipairs(state.findings) do
			if finding.tool ~= "leak" then sanitizer_failures = sanitizer_failures + 1 end
			local log = nil
			for _, case in ipairs(state.cases) do
				if case.label == finding.case then log = case.log end
			end
			print(("  %s %s: %s%s"):format(finding.tool, finding.case or "?",
				finding.first_line, log and (" [" .. log .. "]") or ""))
		end
	end
	if instrument_spec.gcov then
		local coverage = instrument.coverage()
		print(("instrument: coverage %s%s"):format(
			instrument.coverage_text(coverage),
			coverage.err == nil and coverage.json_path ~= nil
				and (" -> " .. coverage.json_path) or ""))
	end
	report_path = instrument_report.write()
	print(("instrument: report %s"):format(report_path))
end

if #failures > 0 then
	error("nvme-check: failures", 0)
end
if sanitizer_failures > 0 then
	io.stderr:write(("nvme-check: %d sanitizer finding(s); see %s\n")
		:format(sanitizer_failures, report_path))
	os.exit(1)
end
