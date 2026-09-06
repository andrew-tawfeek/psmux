# psmux 3.3.8-reliability.1

This fork release addresses disappearing sessions, empty successful listings,
command-triggered server exits, and stalled control requests under I/O load.
It is based on upstream `05ade2211d7ef6aa2f6bab42f0a7ea2bbb506d4f` and is a
custom fork build, not an official upstream release.

## Changes

- Discovery preserves uncertain live registrations. Process identity uses PID
  plus creation time, and read commands do not automatically reap live servers.
- Creation, rename, and warm claim reserve ownership before publishing coherent
  registry manifests. Cleanup checks generation and preserves replacement data.
- AUTH and response framing are strict and bounded. Failed or incomplete listing
  queries return errors and nonzero exit status instead of empty success.
- Command errors are isolated from the server loop. Failed respawns preserve the
  original pane, and explicit unknown shutdown targets cannot kill the current session.
- Namespace routing is consistent, including inherited namespaces and session
  names that require reversible filesystem encoding.
- PTY input, output staging, pipe sinks, request queues, and connection handling
  have explicit bounds. Warm-pane refill and internal commands run off the main loop.
- Panics append diagnostics without deleting registration. Session-ID allocation
  validates lock ownership and counter persistence instead of stealing old locks.
- Build provenance refreshes after source changes and linked-worktree changes.
- New clients do not claim legacy warm servers during an upgrade; they start
  fresh servers while existing named sessions remain connectable.

## Verification

The core reliability candidate passed all Cargo target
checks, 196 targeted tests across 27 reviewed modules, four discovery fault cases,
and 55 isolated lifecycle/load commands. Runtime checks included rejected
respawns, live-owner rename collision, inherited namespace routing, warm-pane
creation, a nonreading pipe sink, output flood, and cancellation. Existing user
processes and registry files were unchanged. Four additional scratch-registry
tests cover the legacy warm compatibility gate. The versioned release is rebuilt
from its tagged source and checked again before installation.

The full upstream suite is reserved for CI or a disposable Windows environment:
some tests create default-namespace sessions or terminate processes by image name.
Long interactive sessions, cross-version behavior, and overnight load tests are
broader acceptance tests; these targeted checks are not a claim of exhaustive correctness.

## Building and testing

`scripts/Build-LocalFork.ps1` performs a locked release build and stages all three
aliases with a source snapshot and hash manifest without changing an installation.
`scripts/Get-PsmuxDiagnostic.ps1` collects read-only local evidence, optionally
using bounded authenticated health probes. Keep its output private.

Compile the test executable with `cargo test --locked --bin psmux --no-run`, then
pass the emitted test executable path to `tests/audit_reliability_units.ps1`.
The two runtime harnesses, `tests/audit_discovery_faults.ps1` and
`tests/audit_lifecycle_faults.ps1`, require the new executable's explicit path and
SHA-256. They isolate data and namespaces, verify the real baseline, and clean up
only their own test processes.

## Upgrade behavior and limits

Replacing executable files does not change servers already running in memory.
Keep active servers alive to preserve their programs; recreating panes can restore
layout and working directories but cannot restore arbitrary process memory or
unsaved application state. New clients bypass legacy warm servers rather than
claiming old code or risking a concurrent claim during standby retirement.

Overload returns a visible error or disconnects a slow consumer. A timed-out
command has an unknown outcome and should not be blindly retried if it changes
state. Pipe sinks stop explicitly on overflow or permanent failure; their output
can therefore be incomplete. Legacy names already ambiguous under the old
delimiter scheme are not silently migrated.
