<!-- SPDX-FileCopyrightText: 2026 Jesper Wendel Devantier -->
<!-- SPDX-License-Identifier: BSD-2-Clause -->

# Architecture

nvme-check organizes tests into **test suites**: any child directory of
`tests/` containing a `workflow.lua` is a suite.

A suite describes one or more tests to run and defines the **driver** suited
to run them (set on the suite, overridable per test). A driver is a [makac
action](https://jwdevantier.github.io/makac/concepts/actions.html): it
receives the test's data and does the work required to actually run the test.
Three drivers ship with nvme-check:

- [`base`](drivers/base.md), where you define the function that runs the
  test;
- [`qemu-vfio`](drivers/qemu-vfio.md), which boots an
  architecture-appropriate VM, hot-plugs the declared NVMe device(s),
  compiles the program described by the test, copies it in over SCP and runs
  it;
- [`qtest`](drivers/qtest.md), which runs a host-native program that spawns
  QEMU with `-accel qtest` and drives it over the qtest protocol.

The `nvme-check.lua` script itself auto-discovers test suites and can
enumerate or run tests — and provides a PyTest-inspired [tag filtering
language](user-guide.md#selecting-test-cases) to run only a subset of tests
based on how they are tagged.

## Major components

- `nvme-check.lua` — the test runner: discovers suites
  (`tests/*/workflow.lua`), collects their tests, filters them by the query
  arguments, then runs or lists (`--list`) what matched.
- `tests/<suite>/workflow.lua` — describes the tests to run; each test may name
  its driver (`uses`) and hands its data (`with`) to that driver.
- `testlib/lib/selection.lua` — the filtering: turns the collected tests plus
  the query arguments into concrete test-cases.
- The drivers:
  - `testlib/lib/qemu_vfio.lua` — `qemu-vfio`: resumes the architecture's VM,
    hot-plugs and binds the declared NVMe devices, builds the test, copies it
    in and runs it; the exit code decides success.
  - `testlib/lib/qtest.lua` + `src/qtest` — `qtest`: a host-native test against
    a `-accel qtest` QEMU over the qtest protocol.
  - `testlib/lib/base.lua` — `base`: calls the test's `run` function; a raise
    is a FAIL, anything else a PASS.
- `testlib/lib/arch.lua`, `guest.lua`, `nvme.lua`, `images.lua` — the VM
  machinery: architecture definitions, base-image builds, `guest.boot`, QMP
  device hot-plug and vfio-bind.
- `build.zig` + `src/` — the build setup and shared test library; compiles each
  test program statically for the guest architecture.
  - `src/vfn` binds the libvfn C API (conveniences belong in `src/vfntest`).
  - `src/nvme` defines the NVMe spec structures and constants — the closest
    equivalent to QEMU's `include/block/nvme.h`.
  - Suites keep vendor-specific deviations and definitions internally.
- `tests/<suite>/programs/*.zig` — the test programs; their `test {}` blocks run
  inside the guest against the controller at `$NVME_BDF`.

## Architectures

Tests run on amd64 (KVM) and s390x (fully emulated): little- and big-endian
guests executing the same test binaries. NVMe structures are little-endian,
so the point of the second architecture is flushing out host-endian
assumptions — which is why all byte-order conversion is localized in
`src/nvme/spec.zig`, host-testable and identical for every test program.

## State on disk

Everything generated is local and gitignored:

- `.makac/vm-images/` — cached VM state, one directory per base-image
  generation (see below); per-test-case raw NVMe disks; instance-id files.
- `.makac/qemu/img/` — base image build state and `serial.log`.
- `.makac/qemu/<vm>/` — per-run VM state, including the disposable disk copy.
- `logs/` — test run logs.

Booting and provisioning a guest takes minutes, so three layers are cached: the
cloud-init'd **provisioned image**; a **saved VM state** captured after booting
it once, which tests resume in seconds; and a throw-away **session disk** per
running VM, so the cache itself is never written to.

### Layout

```text
.makac/vm-images/nvme-amd64-base/6d53f8fb4359/
├── provisioned.qcow2
├── metadata.json
├── states/
│   └── amd64--pc-q35-11.2--4da7c56f390d.qcow2
└── last-used/
    └── amd64--pc-q35-11.2--4da7c56f390d.qcow2   # 0 bytes
```

The path names what the cached state is valid for:

- `nvme-amd64-base` — the image name, one per architecture.
- `6d53f8fb4359` — the **image key**: a hash of the image's inputs (upstream
  image, templates, SSH key, packages, build arguments).
- `amd64` — the guest architecture.
- `pc-q35-11.2` — the **machine type** as QEMU resolved it; a saved state
  requires an exact match.
- `4da7c56f390d` — the **configuration hash**: the VM command line minus disk
  path and SSH port — memory, CPU model, device topology.

Everything a state depends on is in its path, so a changed image or an upgraded
QEMU finds no state and seeds a new one instead of resuming incompatible state.
A state is several hundred MiB.

Each file under `states/` has a same-named, empty file under `last-used/`. Only
that file's mtime matters: it is touched when a session is copied from the
state. The state itself is written once, so its mtime is its creation time, and
a directory's mtime would change merely by adding children.

## Reclaiming state

`./nvme-check.lua gc` deletes state unused for `--retain-days N` (default 7),
then any generation left without state. It boots nothing, needs no QEMU, and
refuses while a VM runs. Deleted state is rebuilt on demand, so reclaiming costs
time, never correctness.

Never delete `provisioned.qcow2` alone: a surviving state references it as its
backing file. Delete a generation directory, or nothing. `rm -rf .makac` remains
a complete reset.
