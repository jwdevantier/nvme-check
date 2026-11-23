# Spec: Test-Writer-Owned Parameterization

## Problem

`qemu-vfio` is gaining support for a second QEMU NVMe controller, `vnvme`, alongside the existing `nvme`.

This introduces a new dimension to test applicability: a test may support one or both devices, potentially in combination with different architectures.

Architecture is already a special case in nvme-check: `qtest` and `qemu-vfio` use it, while other/future backends may not. The existing top-level `-a <arch>` therefore does not generalize well as more backend-specific parameters are introduced.

## Context

nvme-check already has a tag-based test selection mechanism. Tests have explicit tags, and the runner can filter the collected tests using tag expressions.

The goal is to retain that model rather than introduce a second mechanism for selecting driver parameters.

In particular, test collection should produce the complete set of concrete test cases **before** tag filtering is applied.

## Proposed design

### Test writers own parameterization

A test may define a top-level `params` array containing the concrete parameter combinations against which that test should be run.

For example:

```lua
params = {
    { arch = "amd64", dev = "nvme" },
    { arch = "amd64", dev = "vnvme" },
    { arch = "s390x", dev = "nvme" },
}
```

The test writer is responsible for deciding which combinations are meaningful. The runner and backend do not determine whether a particular combination is supported.

The parameter representation is an array of tables rather than a Cartesian-product specification. Helpers for conveniently constructing such arrays are deliberately outside this design.

### Parameters are opaque to the runner

The runner understands only that each parameter table represents one concrete parametrization of the test.

Parameter keys and values have no special meaning to the core runner. For example, `arch` and `dev` are simply parameters supplied by the test writer and subsequently passed to the backend.

Opaque also means unvalidated: the runner does not know which parameter, if any, is an architecture, so it performs no up-front "is this arch configured?" pre-flight. That check belongs to the driver, where the parameter is interpreted.

### Enumeration produces concrete test cases

For each entry in `params`, test enumeration produces a distinct concrete test-case entry.

The concrete test-case name is:

```text
<testname>[<key>=<value>,...]
```

For example:

```text
inspect[arch=amd64,dev=nvme]
inspect[arch=amd64,dev=vnvme]
inspect[arch=s390x,dev=nvme]
```

Keys are emitted sorted, so the name does not depend on Lua table iteration order, and values must be strings. `params`, if present, must be a non-empty array of tables (an empty array is a load error).

The representation is **stable between runs**, so the concrete name can be used as a stable query/filter target.

A test with no `params` continues to produce a single, unparameterized test case.

The concrete name is a *label*. The test's `name` stays the base name (`inspect`), and that is what drivers receive as `with.name` — binary and disk names stay free of brackets.

### Parameters become tags

Each parameter value also contributes a tag of the form:

```text
<key>=<value>
```

For example:

```lua
params = {
    { arch = "s390x", dev = "vnvme" },
}
```

combined with:

```lua
tags = { "fast", "nvme14m" }
```

produces the effective tags:

```text
{
    "fast",
    "nvme14m",
    "arch=s390x",
    "dev=vnvme",
}
```

Parameter tags therefore participate in the existing tag-selection mechanism without introducing a separate parameter-selection mechanism. Duplicate tags are collapsed.

The concrete name is also an implicit tag, alongside the suite and the base test name, so one parametrization can be named directly:

```text
--where 'inspect[arch=s390x,dev=vnvme]'
```

### Architecture is no longer special

The existing top-level `-a <arch>` option is removed.

Architecture is represented through `params`, for example:

```lua
-- example, registering a test in tests/nvme14m/workflow.lua
return {
  uses = "nvmecheck:qemu-vfio",
  tests = {
    {
      name = "inspect",
      tags = { "nvme14", "fast" },

      -- NEW - during test collection, add one "test case" instance per params entry below
      params = {
        { arch = "amd64", dev = "vnvme" },
        { arch = "amd64", dev = "nvme" },
        { arch = "s390x", dev = "nvme" },
      },

      with = {
        program = "programs/inspect.zig",
        nvme = {
          drive = "64M",
          ctrl = {
            logical_block_size = 512,
            physical_block_size = 512,
          },
        },
      } 
    },
  }
}
```

A backend which does not use architecture need not define an `arch` parameter. Likewise, `qemu-vfio` may define both `arch` and `dev`, while `qtest` may define only `arch`.

The `archs` test key is removed along with it: a test that runs on only one architecture says so in `params`.

Because parameter tags contain `=`, `[`, `]` and `,`, the tag-expression lexer accepts those characters in identifiers. Matching stays exact: `arch=s390x` selects only cases carrying that parameter, and a hand-written `tags = { "s390x" }` selects only tests actually tagged `s390x`.

The positional `suite:test` selector accepts either the base test name (every parametrization) or one concrete name (exactly that parametrization).

## Consequences

### `--list` remains authoritative

`-l` / `--list` can enumerate the actual concrete tests collected for execution after tag selection.

There is no later backend-level `supported()` or parameter-selection phase that can invalidate a listed test.

Thus:

```text
collection → parameter expansion → tag filtering → execution
```

and `--list` reports the same concrete test universe that execution would use. It prints one line per concrete case — `<suite>:<concrete name>` and the effective tags — and the architecture column is gone with the notion that every test has an architecture.

### Tags are the only selection mechanism

There is no separate mechanism for selecting parameter values.

The existing tag mechanism selects both:

- ordinary test metadata, e.g. `fast`, `nvme14m`
- generated parameter metadata, e.g. `arch=s390x`, `dev=vnvme`

The removal of `-a <arch>` means tags become the sole test-selection mechanism.

### Drivers remain simple

No new driver-level `opts`, `supported()`, or option-validation interface is required.

Once parameterization has occurred, the driver receives a concrete test case together with its parameters and performs the existing execution action. The runner hands over the case's parameter table as `with.params` (`with.params.arch`, `with.params.dev`, …), next to `with.suite`, `with.name` and `with.case` (the concrete name). A declaration that sets `with.params` itself is a load error.

The test writer, rather than the driver, determines which parameter combinations constitute actual tests.
