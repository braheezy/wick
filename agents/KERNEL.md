# Building Wisp's ARM64 kernel

Run `zig build kernel` on Apple Silicon with Zig 0.17.0 and an ARM64
BuildKit v0.26.2 worker. This opt-in step produces `zig-out/kernel/Image` and
`zig-out/kernel/config`. It checks SHA-256 for both files before installation.
A first build needs network access and enough space for the Linux source tree,
object files and builder layers. The compile uses six jobs. Wisp itself only
needs the uncompressed Image. Normal builds, pure tests and VM launches never
invoke Docker to build a kernel.

The Linux 7.4 profile keeps 4 KiB guest pages. It enables
`CONFIG_TRANSPARENT_HUGEPAGE` so the [page cache](https://github.com/torvalds/linux/blob/v7.4/include/linux/pagemap.h)
can group adjacent pages into large folios. Anonymous huge pages use the
`madvise` policy. [FUSE](https://github.com/torvalds/linux/blob/v7.4/fs/fuse/file.c)
limits a folio to a single request in `fuse_init_file_inode`. Wisp's
128 KiB maximum write bounds the folio size even when a read request
can carry more data. The generation checks and one-second expiry still
apply to buffered Mac binds. The streaming and generation kernels
use [adaptive verification](NOTES.md#balanced-live-binds) on balanced
reads when the host sets OPEN bit 28. Rebuild and verify both Image
locks and the release bundle lock when changing this reader.

For [Wick streaming and PTYs](DETACHED.md#streaming-and-terminals),
`zig build kernel-stream` uses the same locked inputs with `CONFIG_UIO=y`
plus `CONFIG_UIO_PDRV_GENIRQ=y` and `CONFIG_EXT4_FS_SECURITY=y`. The
last option lets ext4 store file capabilities copied up through OverlayFS.
The streaming kernel includes the [generation reader](#shared-generation-experiment)
and change-time comparison for [managed Mac binds](NOTES.md#balanced-live-binds).
It also [changes filemap_read](../guest/kernel/filemap.sed) in
[Linux 7.4 mm/filemap.c](https://github.com/torvalds/linux/blob/v7.4/mm/filemap.c).
For a single user buffer on ARM64 without highmem, copy a range larger
than one page within a referenced folio directly through `copy_to_iter`.
The generic [copy_page_to_iter](https://github.com/torvalds/linux/blob/v7.4/lib/iov_iter.c)
loops over individual pages. Keep that path for other iterators, small
copies and any remainder after partial progress. The change leaves the
file size check, cache flush, folio references and user access checks in place.
The [build](../guest/kernel/Dockerfile) checks both the original and edited
file hashes. This applies to buffered reads throughout the streaming guest.

The `stream-runtime` target also checks the input and output hashes of
Linux 7.4 `net/core/rtnetlink.c` around an edit to `rtnetlink_rcv_msg`.
It returns EACCES for non-GET requests from tasks with no_new_privs,
which includes every container workload. The launcher retains its ability
to configure bridges before setting that flag. The guest probes this
guard before permitting NET_ADMIN. Zig verifies [both hashes](../guest/kernel/stream.sha256)
before installing `zig-out/kernel-stream/{Image,config}`. The stock target
omits these edits and has a separate lock.

Use `BUILDKIT_HOST` or `-Dkernel-builder=unix:///path/to/buildkit.sock`
to select a worker. For a machine with Wick already installed, start its
builder. Zig compiles the bootstrap client from the same source as Wick.

```sh
wick buildx inspect --bootstrap
export BUILDKIT_HOST="unix://$HOME/.wick/buildkit.sock"
zig build kernel
zig build kernel -Dkernel-rebuild=true
```

The rebuild flag bypasses the Zig and BuildKit caches. Each build must
match [both locked outputs](../guest/kernel/artifacts.sha256).

## Change time experiment

`zig build kernel-ctime` installs
a separate image and config under `zig-out/kernel-ctime/`. The
[BuildKit target](../guest/kernel/Dockerfile) checks the input and
output hashes of the [Linux 7.4 edit](../guest/kernel/ctime.sed)
and Zig verifies [both artifacts](../guest/kernel/ctime.sha256).
The edit includes inode change time in the FUSE automatic invalidation
decision for regular files without writeback caching. Use only for the
[held descriptor probe](BENCHMARKS.md#held-descriptor-invalidation).

## Boot entropy

The smoke loader fills a private 32-byte property in each VM's copy of
the device tree using Zig Io.randomSecure. Only after success does it
rename the property to rng-seed. The source template carries no trusted
seed. Linux 7.4 [drivers/of/fdt.c](https://github.com/torvalds/linux/blob/v7.4/drivers/of/fdt.c)
passes this to [drivers/char/random.c](https://github.com/torvalds/linux/blob/v7.4/drivers/char/random.c).
Embedders still supply their own DTB. The [image check](DETACHED.md#docker-hub-image-compatibility)
requires nonblocking random bytes before any registry work.

## Shared generation experiment

Build with `zig build kernel-generation`.
This target inherits the change-time edit and adds a private read path
to Linux 7.4. BuildKit verifies the input and output hashes of `fs/fuse/file.c`
and `fs/fuse/fuse_i.h` when applying [the hooks](../guest/kernel/generation.sed)
and [reader](../guest/kernel/generation.h). Zig checks the [separate locks](../guest/kernel/generation.sha256).
Use only with the paired smoke host. See the [private ABI](NOTES.md#shared-read-validation)
and [reproduction commands](BENCHMARKS.md#shared-read-validation).
Use the updated host and image together for the [poll completion
tests](BENCHMARKS.md#ordered-host-edits). Earlier generation images
may ignore the poll counter or lack the [demand register](NOTES.md#shared-read-validation).
The demand probe checks that the guest actually issued requests.
The generation guest also rejects buffered
mmap under automatic invalidation and routes splice through read_iter.
The [managed probe](NOTES.md#cooperative-generation-cache) requires the
matching generation image and adds a shared epoch per FUSE inode.
This image enables [balanced live binds](NOTES.md#balanced-live-binds)
by default on serial `project-ro` and `project-rw` exports. Its shared table starts at byte
40 and spans multiple guest pages. Map the full structure when changing
the private ABI and update the host and Image lock together. Use
`project-direct` or `project-rw-direct` for strict reads.

## Paired direct read experiment

Run `zig build kernel-pipeline`.
This target starts from the stock Linux 7.4 build, verifies
`fs/fuse/file.c` before and after [the edit](../guest/kernel/pipeline.sed),
and includes [the paired reader](../guest/kernel/pipeline.h).
Zig verifies the [separate artifact locks](../guest/kernel/pipeline.sha256)
before installing `zig-out/kernel-pipeline/Image` and its config.
The config hash matches stock. Stop the builder before measuring.
See the [guest checks and timings](BENCHMARKS.md#paired-direct-reads).

Use this kernel only for experiments. It waits for accepted background
requests to complete even if interrupted. Kill latency under a stalled
backend and forced disconnect during a pair remain unverified.

## Boot and test

```sh
kernel="$PWD/zig-out/kernel/Image"
work=$(mktemp -d)
zig build embed -- "$kernel" "$work/one.raw"
zig build embed -Dembed-cpus=4 -Dvm-recovery=true -Dembed-boots=20 \
  -Doptimize=ReleaseSafe -- "$kernel" "$work/four.raw"
zig build linux-smoke -Dfs=true -- "$kernel"
zig build linux-smoke -Dblock=true -- "$kernel"
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -- "$kernel"
```

Sustained image sessions use built-in `CONFIG_OVERLAY_FS` and `CONFIG_TMPFS_XATTR`.
The pair network requires built-in `CONFIG_BRIDGE` and `CONFIG_VETH`.
Rebuild older images with the updated fragment and artifact lock.
VirtioFS is built in. Omit the Ubuntu guest module. The last command uses the
installed Docker client against Wick's private socket. Append `--pull` for
the live Docker Hub test. See [EMBED.md](EMBED.md) for lifecycle boundaries
and the caller's responsibilities.

## Verification on Apple Silicon

After building the managed runtime, run these tests with Zig 0.17.0
and network access for Alpine. Each starts and stops a disposable VM.

```sh
python3 -B src/wick/harness/folio_read_test.py zig-out/bin/wick
python3 -B src/wick/harness/generation_binds_test.py zig-out/bin/wick
```

The [buffered read probe](../src/wick/harness/folio_read.zig) verifies a
patterned file on a read-only Mac bind and an ext4 volume. It checks EOF,
unaligned and vectored reads, inaccessible buffers and resumed reads after
a partial fault. On ext4 it also tests sparse regrowth and runs a reader
alongside 256 truncate and rewrite cycles. The second test checks managed
bind reuse, host changes and writes from another container. It also
primes a 96 MiB file, edits already dirty Mac mappings and waits 1.1 s.
After reading an unchanged prefix it closes a sequential reader early,
reopens the file, checks a read across the 16 MiB
boundary, jumps to the last MiB and returns to offset 64 MiB. It checks
each range and the entire file against host SHA-256 digests. It repeats
the test with a 48 MiB container memory limit, checks truncation and
zero-filled regrowth and requires successful comparisons in the engine
log so a silent fallback to unconditional refills fails the test.

### Linux 7.4.0-wisp

The 8,583,176-byte stock Image passed 20 four-vCPU boots with 256 MiB,
startup rollback, device reset, shutdown with pending disk writes and
persistence after restart. Separate single-vCPU tests passed the block
and VirtioFS smoke checks. All six images, their expanded configs and
the [release bundle](../guest/kernel/bundle.sha256) matched across
independent builds. The builder passed native ARM64 and emulated AMD64
Alpine builds and cache reuse after restart.

In 60 two-vCPU boots of the change-time guest, two ready lines and
three disk completion lines ran into kernel log messages. The Linux 7.4
[TTY output path](https://github.com/torvalds/linux/blob/v7.4/drivers/tty/n_tty.c)
splits the final newline from its text when ONLCR expands LF to CRLF.
[PID 1](../guest/init.zig) now clears ONLCR on the serial console.
All 60 repeat boots had both complete lines and a clean shutdown with
the same host checks.

The managed guest passed Mac bind validation after host and container
edits, route restrictions with NET_ADMIN, volume growth, persistence,
space reclamation and cgroup resource limits. See the [read comparison
with 6.12 and Kiri](BENCHMARKS.md#linux-74-guest-upgrade).

### Earlier Linux 6.12 results

The 7,333,896-byte Image includes cgroup v2 memory, PID and CPU bandwidth
controllers for [Wick resource limits](DETACHED.md#resource-limits). The Image
and expanded config matched across two independent builds and the Zig lock
check. A four-vCPU ReleaseSafe run with 256 MiB verified startup rollback,
shutdown with pending disk I/O and persistence across two boots. Rebuild the
kernel before running limited workloads with an older checkout's Image.

The earlier 7,192,584-byte Image and expanded config matched across a candidate
build, the Zig target and a forced recompile. The [restart measurements](EMBED.md)
cover the complete VM lifecycle. The guest ran on one through four vCPUs.
The block and VirtioFS probes also passed on the previous Ubuntu kernel.

With that earlier kernel and Docker CLI 29.10.2, a ReleaseSafe live Alpine run
took 2.958 seconds including the registry pull and 76 ms warm. Both printed
`hello from wisp` and exited zero. The offline fixture and `--disconnect`
recovery check passed. Linux 6.12.121 resets Virtio devices on shutdown
(`drivers/virtio/virtio.c`, `virtio_dev_shutdown`). Wisp records the completed
control exchange before reset and checks cumulative filesystem reads. A
reset during an active foreground run follows Wick's guest-loss path.

## Inputs and updates

- [Dockerfile](../guest/kernel/Dockerfile) pins the Linux 7.4 tarball
  from [kernel.org](https://cdn.kernel.org/pub/linux/kernel/v7.x/sha256sums.asc)
  and the Alpine 3.22.2 base image. The toolchain uses GCC 14.2 and binutils
  2.44. The fixed build date and identity follow Linux 7.4
  `Documentation/kbuild/reproducible-builds.rst`. The displayed build date
  is synthetic.
- [packages.sha256](../guest/kernel/packages.sha256) locks ARM64 APK filenames
  and contents, including transitive dependencies. The build fetches those
  exact files from Alpine v3.22 main, verifies their hashes and uses apk's
  signature checks. If upstream removes a package, a cold build fails.
  Keep a copy of the verified inputs for long-term offline use.
- [wisp.config](../guest/kernel/wisp.config) is an allnoconfig fragment.
  Linux resolves dependencies and the build rejects any requested line that
  is absent from the expanded configuration. The board supports four CPUs
  and uses built-in drivers. This profile targets the tested Wisp and Wick
  workflows. It lacks loadable modules and the optional UIO benchmark path.
- The host also passes the patches required for the selected target. Source extraction,
  configuration and compilation run with networking disabled.

For an intentional upgrade, verify the new upstream release and review its
Kconfig changes. To regenerate the APK closure in the pinned ARM64 Alpine
base, run the following in an empty directory inside that builder.

```sh
apk fetch --no-cache --recursive gcc musl-dev binutils make perl bc bison flex \
  openssl-dev linux-headers diffutils xz findutils coreutils bash elfutils-dev
LC_ALL=C sha256sum *.apk
```

Review the versions and hashes before updating the lock. Build into a private
scratch directory to inspect candidate outputs without replacing a verified
kernel. Run this from the repository root with the desired Docker context.

```sh
candidate=$(mktemp -d)
docker buildx build --platform linux/arm64 --output "type=local,dest=$candidate" guest/kernel
(cd "$candidate" && shasum -a 256 Image config)
```

Review the expanded config, boot the candidate and repeat the tests above.
Update the artifact lock only after independent compiles agree. Keep source
archives, builder caches and binary outputs out of the repository.
