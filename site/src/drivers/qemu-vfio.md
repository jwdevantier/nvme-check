<!-- SPDX-FileCopyrightText: 2026 Jesper Wendel Devantier -->
<!-- SPDX-License-Identifier: BSD-2-Clause -->

# The `qemu-vfio` driver

`uses = "nvmecheck:qemu-vfio"`. For each concrete test-case it resumes the
baseline VM of the test-case's `arch` parameter, wires the declared NVMe
devices, builds the test binary for the guest architecture, copies it into the
guest and runs it. Program exit code determines success.

The test runs inside the guest with the controller bound to `vfio-pci` —
unbound from `nvme.ko`, no kernel NVMe driver in the path. The test binary
talks to the device directly: composing commands, ringing doorbells, decoding
completions.

## What a run looks like

For one test-case:

1. A disposable copy of the architecture's saved-state image is resumed from
   its base snapshot (`guest.boot`).
2. An NVMe controller is hot-plugged with the declared device parameters,
   backed by a fresh raw disk under `.makac/vm-images/`.
3. The controller is bound to `vfio-pci` in the guest.
4. The test binary, cross-compiled statically for the guest architecture, is
   copied in and executed, reading the controller BDF from `NVME_BDF`.
5. The VM is shut down with a clean QMP quit (`ctx.down()`).

The first run per architecture is slow: it downloads a cloud-init-enabled
base image and boots it once to apply one-time customization, then snapshots
the running VM into an immutable saved-state image. Every test after that
resumes a disposable copy of that snapshot — an accelerated VM resumes in
seconds — and gets a fresh copy of its raw disk. Changing the base-image
inputs or the resolved QEMU machine type automatically creates a new saved
state instead of attempting an incompatible resume.

To follow the image build while it runs, set `MAKAC_IMG_VERBOSE=1` or tail
the serial log:

```sh
tail -f .makac/qemu/img/<image>/serial.log
```

```
 HOST                                GUEST  (resumed at the baseline snapshot)

 QMP: loadvm                ----->   VM is live in seconds, no boot

 QMP: device_add            ----->   NVMe controller appears on the PCI bus,
 (declared ctrl params +             backed by a fresh raw disk
  fresh raw disk)

 ssh: bind script           ----->   controller leaves nvme.ko, opens via
                                     /dev/vfio; its BDF becomes NVME_BDF

 zig build (static, guest arch)      (nothing on the guest yet)

 scp test binary            ----->   /tmp/<test>

 ssh: NVME_BDF run          ----->   zig test runner drives the controller
                                     through libvfn: queues, doorbells,
                                     CQEs, no kernel NVMe driver in between
                            <-----   stdout, stderr, exit code

 QMP: quit                  ----->   clean shutdown; live-disk writes and the
                                     raw NVMe disk are discarded
```

Note where the arrows cross: only QMP and SSH/scp bridge host and guest, and
the test binary is the only thing that ever touches the device directly.

Test programs are written in Zig, built with `zig build`. The deciding factor
is the toolchain: one command cross-compiles a static musl binary for
whichever architecture the guest runs — so guests (including the fully
emulated s390x one) never compile anything. The driver is indifferent to the
language; a statically linked C binary would work the same way.

## `with` shape

| Key | Type | Meaning |
|---|---|---|
| `program` | string (required) | Zig test root, relative to `tests/<suite>/` |
| `nvme` | spec, spec[], or `fun(ctx, with): string[]` | device setup for `dev = "nvme"` (see below) |
| `vnvme` | same type — one spec, a list, or a function | device setup for `dev = "vnvme"` |
| `machine_args` | string[] | raw QEMU argv appended to the machine args, for devices QMP cannot hotplug |
| `pre_test` | `fun(ctx, with)` | after devices are added and bound, before the program runs |
| `post_test` | `fun(ctx, with, result)` | always runs (finally), even on failure — collect artifacts, clean up |

Each device spec is declarative: a single cluster spec
(`{ drive = "64M", ctrl = { ... } }`), a list of them (multi-controller
tests), or a function that adds/binds its own devices via `ctx` and returns
the BDFs. A bare size in `drive` resolves to a fresh per-run raw disk at
device-add time.

Same *type* for every device, not the same spec *keys*: what a spec may
contain follows the device. `subsys`/`ns` exist only on `nvme` — a device with
one implicit namespace rejects them instead of ignoring them.

The namespace of an explicit-namespace spec attaches to the **controller's**
nvme-bus (the spec's `ns.bus` defaults to the ctrl id, never the subsys id);
`nvme-ns` realize then reparents it to the subsystem bus.

### Devices that cannot be hotplugged

`device_add` is how every other device gets in, but some cannot be added to a
running machine — `nvme-subsys` is one (“can not be hotplugged on this
machine”), and anything FDP-related needs one. Declare those on the command
line the VM's state image is resumed with:

```lua
with = {
  program = "programs/write.zig",
  -- appended verbatim to the arch's base machine args
  machine_args = {
    "-device", "nvme-subsys,id=fdp-subsys,nqn=fdp-subsys,fdp=on,fdp.nruh=4",
  },
  -- the controller joins it by id; fdp.ruhs is a namespace property
  nvme = { drive = "64M", ctrl = { subsys = "fdp-subsys" },
           ns = { ["fdp.ruhs"] = "0" } },
}
```

Keep `machine_args` to devices with no vmstate (a subsystem qualifies): the
driver starts the VM with them and *then* loads the state snapshot. The
controller and namespace still go through QMP (`ctx.add_nvme`), so they are
bound to vfio-pci the same way as anywhere else.

### Choosing the device

| Key | Device |
|---|---|
| `params.dev` | which QEMU device backs the controller; absent means `nvme` |
| `with.nvme` | the spec used by `dev = "nvme"` — QEMU's test device |
| `with.vnvme` | the spec used by `dev = "vnvme"` — its production controller |

`dev` is an ordinary parameter, so one test program can be checked against
more than one controller:

```lua
{ name = "inspect", tags = { "nvme14", "fast" },
  params = {
    { arch = "amd64", dev = "nvme" },
    { arch = "amd64", dev = "vnvme" },
    { arch = "s390x" },
  },
  with = {
    program = "programs/inspect.zig",
    nvme  = { drive = "64M", ctrl = { logical_block_size = 512 } },
    vnvme = { drive = "64M", ctrl = { logical_block_size = 512 } },
  } }
```

The key *is* the device name: the driver reads `with[params.dev]`, and nothing
is whitelisted. A custom QEMU build with its own `nvme`-like controller needs
only `with.mydevice` and `dev = "mydevice"`; an unknown name is QEMU's to
reject at device-add time.

`vnvme` is QEMU's hardened, minimal controller: the mandatory command set only,
no CMB/PMR/ZNS/SR-IOV, no Format NVM, fixed Identify strings, and one
*implicit* nsid-1 namespace fed by `drive`. It has no subsystem or namespace
objects at all, so `subsys`/`ns` in a `vnvme` spec is an error rather than a
silently ignored key. What it does take are the block properties (`drive`,
`logical_block_size`, `physical_block_size`, `min_io_size`, `opt_io_size`,
`discard_granularity`, `write-cache`, `share-rw`) plus `serial` and
`num_queues` — all through `ctrl`, exactly like the test device's.

## Writing test programs

A test's `with.program` is an ordinary Zig test root under
`tests/<suite>/programs/`; its `test {}` blocks run in the guest against the
controller, once per test-case. The driver sets the `NVME_BDF` environment
variable to the PCI BDF of the freshly-bound controller inside the guest, and
the test binary reads it to find its device. Never set it yourself:

```zig
const common = @import("common");

test "identify shows feature support" {
    const ctrl = try common.ctrl();  -- opens the controller from NVME_BDF
    -- build a command, submit, assert on the decoded CQE ...
}
```

A suite may have as many test programs as it needs — each test entry points
at its own program. Nothing scans `programs/`; a program file that no entry
names never builds or runs.

If test programs need shared code — opening the controller from `NVME_BDF`,
common teardown — put it in a `common.zig` in the suite directory: `build.zig`
then exposes it to every program as the `common` import (only if the file
exists), and `common.zig` re-exports further suite files as needed, e.g.
`pub const spec = @import("spec.zig");`.

Where definitions live:

- Structures, constants and decoders that belong to the NVMe spec at large
  belong in `src/nvme` — shared by all suites, host-testable on both
  architectures. (See [Architecture](../architecture.md#major-components).)
- Non-standard or vendor-specific material — OCP commands, suite-specific
  helpers — stays in code local to the suite.

The only build configuration a suite can need: if its `spec.zig` has
host-side unit tests, add it to `test_roots` in `build.zig`. Test programs
themselves are self-contained and referenced by path from the workflow.

## Example

A typical declaration (from `tests/tp4176/workflow.lua`):

```lua
{ name = "feature", tags = { "tp4176", "fast" },
  with = {
    program = "programs/feature.zig",
    nvme = { drive = "64M",
             ctrl = { serial = "deadbeef", msi = false, iocqes = 32, iosqes = 64 } },
  } }
```

## Test-cases and test programs

A test's `with.program` is its **test program**: one Zig test root, built
once and then run once per test-case. Every test-case gets its own VM session,
resumed fresh from the base snapshot, against its own raw disk — so the
*test-case* is the isolation unit, and the two test-cases of a test are as
independent as two separate tests. Splitting work across tests costs an extra
workflow entry; it does not buy isolation.

Resume is cheaper than boot but not free (s390x: ~25 s), the more test programs,
the more test cases, the more times the VM needs to be resumed. The granularity
is a trade-off made by the test writer.
Tests that cannot disturb one another should be grouped for speed of execution.
Tests that might render the controller unusable should be isolated to prevent
test interference.
