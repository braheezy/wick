# Wisp and Wick security model

Use this guide when a change affects what a guest, container, or client can
read, modify, reach, or consume. It describes design requirements and review
criteria. Containment of hostile workloads has not been established.

## Trust boundaries

Protect the Mac, the user's files and credentials, and the availability of
the local runtime. Assume a compromised guest kernel can issue arbitrary
device requests and change guest memory while the host is reading it.
Containers sharing a VM also share a Linux kernel. A kernel compromise can
affect every container in that VM.

| Component | Responsibility |
| --- | --- |
| macOS and [Hypervisor.framework](https://developer.apple.com/documentation/hypervisor) | Provide hardware-assisted VM execution and enforce the guest memory mappings configured by the host. |
| Wisp | Choose mappings, validate guest requests, bound device work, and manage VM resources through shutdown. |
| Wick | Decide which files, disks, networks, credentials, and control operations a workload or client may access. |

Treat access to the Wick control socket as privileged. An authorized client
can request powerful operations. Its messages, image contents, project
files, and guest responses still require validation.

## Rules for changes

- **Memory and devices.** Check address arithmetic, lengths, permissions,
  and descriptor chains before constructing host slices. Bound traversal
  and reject cycles. Copy security-sensitive metadata into host memory,
  validate that copy, and use it throughout the operation. Keep backing
  memory valid until all users finish.
- **Files and storage.** Grant access to explicit roots with the minimum
  required permissions. Enforce containment during file operations,
  including archive extraction and concurrent path changes. Account for
  links and special files. Prefer [guest-native storage](WORKSPACES.md)
  when a live host mount is unnecessary.
- **Control and secrets.** Default local sockets to per-user access. Pass
  helpers only the descriptors and credentials they need. Keep secrets
  out of logs, diagnostics, fixtures, and persistent image layers.
- **Networking.** Treat outbound access and published ports as separate
  grants. [Optional NAT](NETWORK.md) can expose reachable LAN services
  to a guest. If a requested restriction cannot be enforced, reject the
  operation before starting the workload.
- **Resource use and shutdown.** Bound allocations, queued work, output,
  and retries. Define who releases each resource on partial startup,
  cancellation, and shutdown. Stop accepting work and drain or cancel
  outstanding operations before releasing their backing resources.

## Review and verification

For each changed boundary, identify who controls the input, which host
operation it can trigger, and what limits the effect. Include a regression
test that checks the protected resource directly. For example, a denied
write should leave the destination unchanged even if the request fails
partway through.

Follow the [repository checks](../AGENTS.md#zig-quality). Keep malformed
input and limit tests runnable without Hypervisor.framework. Prioritize
fuzzing for descriptor chains, MMIO, filesystem requests, and protocol
decoders. For lifecycle changes, exercise partial startup, repeated runs,
and shutdown with work in flight.

Report hardware-backed results separately, including the configuration
tested and any unverified assumptions. A successful client workflow alone
does not establish isolation. See the [architecture requirements](NOTES.md#12-correctness-and-security).
