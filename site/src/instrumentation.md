<!-- SPDX-FileCopyrightText: 2026 Jesper Wendel Devantier -->
<!-- SPDX-License-Identifier: BSD-2-Clause -->

# Instrumentation

`--instrument` runs a normal selection against a QEMU build that you
instrumented, and answers two questions from that same run:

- Did exercising `hw/nvme` trigger a sanitizer diagnostic (ASAN, UBSAN)?
- Which parts of QEMU's `hw/nvme` did the run actually execute (gcov)?

It is the existing suites, unchanged: the same workflows, the same
[drivers](drivers.md), the same `-w` selection and the same test-cases. The
mode adds a probe of the chosen binary, collection of QEMU's own stderr, a
report — and, for gcov, a reset of the counters before the first test-case.

**What a clean run does not mean.** Sanitizers only see the paths the run
executed, and coverage only says which paths those were. A clean ASAN+UBSAN
report is not a security statement, and 0 % in a file does not mean dead code.
Both answers describe this selection, not the device.

## Building the QEMU to test

nvme-check never builds QEMU. You build it, you point `qemu.<arch>.bin` at the
binary ([Configuration](configuration.md)), and the harness only probes and
runs that file. The commands below are for you; nothing in this repository
configures or invokes a QEMU build.

This QEMU revision is meson-only (11.x), so sanitizers and coverage are
**meson options**, not the `--enable-sanitizers` / `--enable-gcov` configure
switches mentioned by older QEMU documentation and older tickets. Those
switches no longer exist in the tree.

ASAN + UBSAN:

```sh
mkdir build-asan && cd build-asan
../configure --target-list=x86_64-softmmu -Dasan=true -Dubsan=true
ninja
```

Coverage:

```sh
mkdir build-gcov && cd build-gcov
../configure --target-list=x86_64-softmmu -Db_coverage=true
ninja
```

- `-Dasan` and `-Dubsan` compose; only `-Dtsan=true` conflicts with them. They
  add `-fsanitize=address` / `-fsanitize=undefined` to the compile *and* the
  link flags, so the whole binary is instrumented, `hw/nvme` included.
- `-Dubsan=true` is **recover mode**: QEMU prints `runtime error: …` and keeps
  running, so a UBSAN finding never changes an exit status. Only the collected
  output can show it.
- `-Db_coverage=true` compiles with `--coverage`, so gcov records line,
  function and branch counts.
- The flags are only meaningful if they reached the `hw/nvme` compile lines.
  Check the generated ninja file — zero means the build is not instrumented:

```sh
grep -c -- '-fsanitize=address' build-asan/build.ninja
grep -c -- '--coverage' build-gcov/build.ninja
```

A coverage run also needs `gcovr` and a `gcov` that matches the compiler which
built that QEMU; both are in this repository's dev shell, so start coverage
runs from `nix develop`. QEMU's own `coverage-*` ninja targets only exist when
gcovr/lcov were installed at configure time, so nvme-check runs gcovr itself
instead of relying on them.

## Configuring nvme-check

One config per instrumented build, as described in
[Configuration](configuration.md). `config.*.lua` is gitignored:

```lua
local qemu_build_dir = "/home/you/qemu/build-asan"
local qemu_binpath = function(arch)
  return tostring(makac.fs.path_join(qemu_build_dir,
    string.format("qemu-system-%s", arch)))
end

return {
  qemu = {
    amd64 = { bin = qemu_binpath("x86_64") },
  },
}
```

Only the architectures you built need an entry; a selection that asks for
another one fails with the usual missing-config-key error.

## Running

```sh
ASAN_OPTIONS=detect_leaks=0 UBSAN_OPTIONS=print_stacktrace=1 \
./nvme-check.lua -c config.qemu.asan.lua \
    --instrument asan,ubsan --artifacts logs/instrumented/asan \
    nvme14m -w 'arch=amd64'
```

```sh
./nvme-check.lua -c config.qemu.gcov.lua \
    --instrument gcov --artifacts logs/instrumented/gcov \
    nvme14m -w 'arch=amd64'
```

The gcov command assumes this repository's dev shell (`nix develop`): gcovr
and the gcov matching the QEMU build live there.

`ASAN_OPTIONS` and `UBSAN_OPTIONS` have to be in the environment that starts
`./nvme-check.lua`: the harness spawns QEMU, so the values in force are the
harness's own. That is explicit on the `qtest` lane and equally true on
`qemu-vfio`, where QEMU inherits the harness's environment.

`detect_leaks=0` is QEMU's own convention: QEMU leaks at exit by design and
its in-tree harnesses disable leak detection for that reason. Without it the
logs fill with leak summaries, and the harness prints a one-time warning.
Leak output is *informational* either way — it is reported, never counted as a
failure. `print_stacktrace=1` makes UBSAN print frames.

## Flags

- `--instrument asan[,ubsan][,gcov]` — what the configured QEMU binary must
  carry. The list composes: one build can be requested as `asan,ubsan`, and
  `asan,ubsan,gcov` works for a build that has all three.
- `--artifacts DIR` — where the run writes its artifacts; required with
  `--instrument` (nothing else writes artifacts).

Requested capabilities are verified, not assumed. Each binary that a selected
test-case uses is probed once, before the run reaches it: a symbol scan
(`nm -a`, falling back to `readelf -Ws`, then `strings`) plus the binary's
`--version`, and the answer is announced in the run output. A run is refused
when a requested capability is missing — naming the binary, the missing
capability, what was requested and what was found:

```text
instrument: /home/you/qemu/build-gcov/qemu-system-x86_64 is not instrumented with requested capability asan
  requested: asan
  found:     (none)
  probe:     nm (symbol scan, no fallback to an uninstrumented run)
```

There is no silent fallback to an uninstrumented binary and no silent "no
data". A stripped binary, or a machine without binutils on `PATH`, fails the
probe itself, with the commands it tried.

`--artifacts` protects previous output. `DIR` must be new, or a directory
nvme-check created before, marked with `.nvme-check-instrument-root`. A new
directory is created and marked; an existing instrumentation root is emptied
before the new run starts. Any other directory — or a plain file — is refused:

```text
instrument: refusing to write into /home/you/logs/run: no .nvme-check-instrument-root marker (pick a new directory or remove it)
```

Forgetting the artifacts root is also a refusal, not a default location:

```text
nvme-check: --instrument requires --artifacts DIR (where the run writes its report and per-case logs)
```

Exit codes are the [usual ones](user-guide.md#exit-codes) — with one
addition: a sanitizer finding does not abort anything. Every selected
test-case still runs, the finding is logged and reported, and the process
exits `1` at the end, after `report.md` is written.

## What ends up in the artifacts directory

| path | what it is |
| --- | --- |
| `report.md` | the run: revisions, binaries, sanitizer environment, selection, per-case results, findings, coverage |
| `selection.txt` | the executed selection, one line per test-case |
| `cases/NNN-<label>.log` | one log per test-case, with the raw QEMU output |
| `coverage.json` | gcovr's own JSON (gcov runs) |
| `coverage.txt` | gcovr's text summary (gcov runs) |
| `.nvme-check-instrument-root` | marker that makes `DIR` safe to wipe |

`report.md` is the thing to read. Its header records the nvme-check revision,
the requested instrumentation and the sanitizer environment in effect, and its
QEMU table records each probed binary with version, sha256 prefix, probed
capabilities, build dir and compiler — so a report says which two revisions
it is about, not just what happened.

Each case log is self-contained: the test-case label, its status, its finding
count, the driver error (for a failing case), then `## qemu output` (QEMU's raw
stderr), `## guest stdout` and `## guest stderr`. The QEMU section is kept even
when there is nothing in it, so "QEMU printed nothing" and "the log is
missing" are distinguishable.

`coverage.json` and `coverage.txt` are only written for a gcov run, and only
ever contain `hw/nvme`: the gcovr filter is `.*/hw/nvme/.*`. They are gcovr's
output verbatim, for tooling; `report.md` carries the same numbers in prose
and tables.

## Reading the results

### Sanitizer findings

Findings are listed in the report's `## Sanitizer findings` section, numbered,
each with the tool that reported it, the test-case it happened in, the first
line of the report, and the verbatim excerpt:

```text
### 1. asan in `nvme14m:inspect[arch=amd64,dev=nvme]`

- first line: `==146388==WARNING: ASan doesn't fully support …`
- scope: `hw/nvme` appears in the excerpt — in scope (a string match, not a verdict)
- log: `/home/you/logs/instrumented/asan/cases/001-….log`
```

The `scope` line is a string match against the excerpt, nothing more: it says
whether `hw/nvme` shows up anywhere in the captured text, which is a hint
about where to look first, not a verdict about whose bug it is. An empty
findings section means the scan found nothing; it is not proof of absence.

### Coverage

The report gives the `hw/nvme` totals for the selection (line, function and
branch: covered, total, percent) and a per-file table sorted by uncovered
lines, with each file's line/function/branch percentages, its uncovered line
count and its number of never-executed functions. Below that, files the
selection never entered at all are called out, and the never-executed
functions are named per file. The stale
`.gcda` deletion is recorded in the same section, with a timestamp, so the
numbers are attributable to this run.

Coverage is only ever `hw/nvme`, only ever this selection, and only ever the
architectures in it. One row is not source: `hw/nvme/trace-events` appears
because QEMU's tracetool emits its generated trace helpers behind `#line`
directives pointing at that file; it carries no functions and no branches.

### Two limitations that matter

- **ASAN aborts QEMU.** The test-case cannot finish, and in a build that is
  also gcov-instrumented that case's counters are never flushed, so its
  coverage is incomplete. A finding and a coverage dip can be the same event.
- **UBSAN continues.** It prints `runtime error:` and QEMU keeps going, so a
  UBSAN finding usually leaves both the test-case status and the coverage
  intact — and can only be found in the collected output.

Leak reports are informational and never fail a run. And a gcov-only build has
no sanitizers: its `0 findings` says nothing about memory safety, just as an
ASAN run says nothing about which lines were covered.

## First results

A snapshot from the first end-to-end runs (2026-12-02) of `nvme14m`
(`arch=amd64`, 12 test-cases) against QEMU
`36df5915b4d` (`11.1.90`), built with gcc 15.2.0, gcovr 8.4:

| | ASAN + UBSAN | gcov |
| --- | --- | --- |
| test-cases | 12 | 12 (same selection) |
| results | 3 pass, 9 fail | 3 pass, 9 fail |
| sanitizer findings | 0 | 0 (build has no sanitizers) |
| `hw/nvme` line | — | 29.2 % (1919/6563) |
| `hw/nvme` function | — | 41.4 % (130/314) |
| `hw/nvme` branch | — | 20.3 % (796/3919) |

The nine failures are pre-existing, not instrumentation fallout: the same
selection fails identically against the uninstrumented build. Three are
test-vs-device expectations (a missing namespace identification descriptor, a
log-page status code, an AEC default), and six are `dev=vnvme` cases where QEMU
rejects the device model outright, so the guest is never reached.

The coverage gaps are large and specific: `hw/nvme/ctrl.c` (the core) is at
33.0 % lines, `ns.c` at 21.6 %, `nguid.c` at 5.0 %, and `hw/nvme/dif.c` — data
integrity, protection information, CRC — is at 0 %, as are compare/verify, DSM,
copy, format, ZNS, FDP, CMB/PMR, SR-IOV and virt resources, security
send/receive, the timestamp and SMART-warning features, migration and
ioeventfd. The `nguid.c` hole is the same one the failing identification-
descriptor assertion points at.

Keep it a snapshot: these numbers describe one revision pair, one selection
and one build configuration. Re-measure after changing any of them.

## Reproducing and next steps

Run the same selection in both modes, then compare: the executed test-cases
should be identical (their `selection.txt` files equal), because identical
selections are what make the two answers comparable at all. A finding, a
failing case and a coverage gap only line up if they describe the same run.

The obvious follow-ups are separate pieces of work: gap-filling suites for the
untouched features above (ZNS, FDP and protection information first), fuzzing,
and fault injection. This mode deliberately does none of those — it measures
what the existing tests do, and nothing more.
