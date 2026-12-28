# Building Wisp's ARM64 kernel

Run `zig build kernel` on Apple Silicon with Zig 0.17.0 and an ARM64
BuildKit v0.26.2 worker. This opt-in step produces `zig-out/kernel/Image` and
`zig-out/kernel/config`. It checks SHA-256 for both files before installation.
A first build needs network access and enough space for the Linux source tree,
object files and builder layers. The compile uses six jobs. Wisp itself only
needs the uncompressed Image. Normal builds, pure tests and VM launches never
invoke Docker to build a kernel.

For [Wick streaming and PTYs](DETACHED.md#streaming-and-terminals),
`zig build kernel-stream` uses the same locked inputs with `CONFIG_UIO=y`
plus `CONFIG_UIO_PDRV_GENIRQ=y` and `CONFIG_EXT4_FS_SECURITY=y`. The
last option lets ext4 store file capabilities copied up through OverlayFS.
The streaming kernel includes the [generation reader](#shared-generation-experiment)
and change-time comparison for [managed Mac binds](NOTES.md#balanced-live-binds).
The `stream-runtime` target also checks the input and output hashes of
Linux 6.12.121 `net/core/rtnetlink.c` around an edit to `rtnetlink_rcv_msg`.
It returns EACCES for non-GET requests from tasks with no_new_privs,
which includes every container workload. The launcher retains its ability
to configure bridges before setting that flag. The guest probes this
guard before permitting NET_ADMIN. Zig verifies [both hashes](../guest/kernel/stream.sha256)
before installing `zig-out/kernel-stream/{Image,config}`. The stock kernel
and its lock remain unchanged.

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
output hashes of the [Linux 6.12.121 edit](../guest/kernel/ctime.sed)
and Zig verifies [both artifacts](../guest/kernel/ctime.sha256).
The edit includes inode change time in the FUSE automatic invalidation
decision for regular files without writeback caching. The stock target
keeps its original locks and skips this stage. Use only for the
[held descriptor probe](BENCHMARKS.md#held-descriptor-invalidation).

## Boot entropy

The smoke loader fills a private 32-byte property in each VM's copy of
the device tree using Zig Io.randomSecure. Only after success does it
rename the property to rng-seed. The source template carries no trusted
seed. Linux 6.12.121 [drivers/of/fdt.c](https://github.com/torvalds/linux/blob/v6.12/drivers/of/fdt.c)
passes this to [drivers/char/random.c](https://github.com/torvalds/linux/blob/v6.12/drivers/char/random.c).
Embedders still supply their own DTB. The [image check](DETACHED.md#docker-hub-image-compatibility)
requires nonblocking random bytes before any registry work.

## Shared generation experiment

Build with `zig build kernel-generation`.
This target inherits the change-time edit and adds a private read path
to Linux 6.12.121. BuildKit verifies the source hashes of `fs/fuse/file.c`
and `fs/fuse/fuse_i.h` before applying [the hooks](../guest/kernel/generation.sed)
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
The stock and change-time image hashes are unchanged.

## Paired direct read experiment

Run `zig build kernel-pipeline`.
This target starts from the stock Linux 6.12.121 build, verifies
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

- [Dockerfile](../guest/kernel/Dockerfile) pins the Linux 6.12.121 tarball
  from [kernel.org](https://cdn.kernel.org/pub/linux/kernel/v6.x/sha256sums.asc)
  and the Alpine 3.22.2 base image. The toolchain uses GCC 14.2 and binutils
  2.44. The fixed build date and identity follow Linux 6.12.121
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
- The host passes only these three inputs to BuildKit. Source extraction,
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
