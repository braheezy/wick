Read [NOTES.md](agents/NOTES.md) for the architecture and [PLAN.md](agents/PLAN.md) for implementation order and acceptance criteria. See [HISTORY.md](agents/HISTORY.md) for archived experiments and measurements.
Read [SECURITY.md](agents/SECURITY.md) when changing trust boundaries, resource access, or isolation.

For open-ended Docker CLI compatibility work, start with [the next Docker CLI feature](agents/PLAN.md#choosing-the-next-docker-cli-feature).
For open-ended Compose compatibility work, start with [the next Compose feature](agents/PLAN.md#choosing-the-next-compose-feature).

Keep agent documentation in `agents/` except for this root `AGENTS.md`.

Suggest commit messages after large changes.

## Zig quality

Run `zig build check` for routine Zig changes. For split-queue changes also run `zig build test --fuzz=10000`.

For Wick changes run `zig build wick-quality` with Python 3 and either Lizard 1.26.2 or uvx. It includes `check` and the [Wick complexity checks](agents/QUALITY.md). Keep only build module roots directly under `src/wick/`.
When ZLint is installed, run `zig build lint` and review warnings in changed Zig files.

Load the `zig-tiger-style` skill before writing, reviewing, or refactoring Zig, including build scripts and generators. Use it to guide design and review the diff before handoff. If the skill is unavailable, apply these baseline rules:

- Prioritize safety, then performance, then developer experience. Use explicit control flow, bounded work, and clear allocation and resource ownership.
- Validate untrusted input with recoverable errors. Assert programmer invariants and use compile-time assertions for ABI layouts and relationships between constants.
- Keep units explicit in names, handle error paths deliberately, and run the pinned Zig formatter and applicable build checks once available.

## Project guardrails

- Target Apple Silicon macOS hosts and ARM64 Linux guests. Use Hypervisor.framework directly via its C interface. Keep SDK details in the host backend and verify availability against the selected SDK and runtime.
- Keep Wisp independently embeddable. Wisp owns virtualization and devices. Wick owns Docker API compatibility, image management, and container policy. Keep container policy out of Wisp's public API.
- Use the pinned Zig toolchain once established. Keep dependencies and abstractions tied to demonstrated needs.
- Cite the upstream revision and relevant section or header for each external ABI or wire behavior. Generate bindings, constants, layouts, and codecs from pinned machine-readable sources where practical. For prose-only sources, use small curated definitions with section references. Handwrite behavior, ownership, and synchronization.
- Edit generator inputs or generator code to update generated outputs. Make regeneration deterministic from local inputs, record provenance, and check for drift. Verify sizes, alignments, offsets, and byte order against independent fixtures or upstream headers.
- Treat guest memory, device requests, and client messages as untrusted. Validate ranges and arithmetic before constructing host slices. Bound traversal, allocations, and pending requests. Specify ownership and teardown ordering before adding asynchronous work.
- Test partial startup, repeated lifecycles, malformed input, and shutdown with work in flight when changing the relevant subsystem. Use disposable guest artifacts and explicit host paths. Default local control sockets to per-user access.
- Keep pure tests usable without hypervisor access and report hardware-backed results separately. Measure performance on equivalent configurations and limit compatibility claims to verified client workflows.
