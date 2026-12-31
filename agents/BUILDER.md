# ARM64 and AMD64 builds

Wick runs upstream BuildKit v0.26.2 in a dedicated Wisp VM on Apple Silicon.
The small host launcher waits on a private Unix socket. The first client
starts Linux. The last disconnect starts an idle timer. The VM powers off
and releases its memory while the launcher keeps the disk locked for reuse.
BuildKit owns snapshots and build cache. Wick owns the images loaded into
the [service pool](IMAGES.md#live-acceptance). Application VMs use their
existing kernel and resource limits.

## Registry retries

Wick retries a failed BuildKit solve twice by default, after one and two
seconds. Set `WICK_BUILD_RETRIES` in the calling shell to a number from
0 to 5. Zero disables retries. Each additional delay doubles. For example,
`WICK_BUILD_RETRIES=3 wick compose up -d` allows four attempts per target.

Retries apply to GET and HEAD manifest requests reporting HTTP 500, 502,
503 or 504 during metadata resolution. Wick starts a fresh BuildKit session
for the failed target. It stops retrying once it observes a build step or
export, and skips authentication failures, missing tags and rate limits.
This setting covers builds, including Compose and Buildx. Standalone image
pulls use a separate transport.

## Native protocol

Wick and the kernel bootstrap tool use [the same client](../src/wick/buildkit/control.zig)
over a Unix socket. The [generator](../src/wick/buildkit/generate.zig) checks the digest
of the [local protobuf projection](../src/wick/buildkit/wire.schema) and emits RPC
paths, enum values and wire keys into the Zig build cache. When updating the
protocol, refresh the declarations from the upstream paths in the projection,
review field and method changes, then update the digest and wire fixtures.

Each solve owns one HTTP/2 connection with Session, Solve and Status RPCs.
BuildKit opens its reverse gRPC connection inside Session. The session owns
stream resources and closes them before the staging directory is removed.
Files are served from explicit build contexts. The exporter ID selects a
caller-supplied destination. OCI contexts and local caches use content stores.
The supported transport is a local Unix socket. SSH grants accept an agent
socket, including SSH_AUTH_SOCK, and forward identity and signing requests.
Raw private key files are unsupported. Load them into an agent before building.
Direct builds accept repeated `--ssh` grants. Bake targets accept SSH lists
with string descriptors or structured `id` and `paths` entries and merge
inherited grants by ID. Use `--set TARGET.ssh=ID=PATH` to replace the list or
`--set TARGET.ssh+=ID=PATH` to append a grant. Later grants with the same ID
replace earlier ones. Raw agent socket forwarding is unsupported.

## Managed profiles

Run `wick buildx create ci --use --driver docker-container` or
`wick buildx create --name ci --use`. Wick treats positional ci as a name.
Both create a Wick profile in `~/.wick/buildx` on the
shared private BuildKit socket. No privileged container is launched.
Profiles share a worker and cache. Use `wick buildx inspect --bootstrap`
to check the worker, `wick buildx ls` to list profiles and
`wick buildx use wick-native` to return to the original default.
Removing the selected profile with `wick buildx rm ci` also restores
wick-native on the next managed command.

Named profiles keep builds in cache unless given an output. Use
`wick buildx build --load -t demo:dev .` to import a tagged ARM64 image.
The original wick-native profile still loads tagged builds by default.
A bare context builds into cache. Explicit loading of untagged images
remains unsupported. Verify with
`python3 src/wick/harness/builder_profiles_test.py zig-out/bin/wick`.

## Local Bake

`wick buildx bake` reads a local docker-bake.hcl by default. Use `-f` for
another HCL or JSON file. The native parser handles literals, bare references,
simple interpolation, groups, inheritance and matrix targets. Full HCL
expressions and functions remain open. Run the following from the repo root.

```sh
python3 src/wick/harness/bake_plan_test.py zig-out/bin/wick
python3 src/wick/harness/builder_profiles_test.py zig-out/bin/wick
python3 src/wick/harness/buildx_registry_test.py zig-out/bin/wick
```

The first test compares offline `--print` plans with Buildx v0.39.1. The
others use isolated homes and disposable VMs. They cover the project command
forms using synthetic groups and scratch images, including the ci-php group.

```sh
wick buildx bake --builder "$(wick context show)" --set web.platform=linux/arm64 web
wick buildx bake -f docker-bake.hcl ci-amd64
wick buildx bake -f docker-bake.hcl --set web-arm64.output=type=registry ci-arm64
wick buildx bake -f docker-bake.hcl ci-php
```

For build and bake, an explicit builder name selects a saved profile first.
The default context and names whose Docker endpoint matches Wick's managed
socket select wick-native without changing the saved profile. Other context
endpoints are unsupported. Automatic loading applies only to tagged native
results. To publish an image, select its export explicitly. Inputs referenced
only through `target:` use cache-only output and a temporary OCI layout.
Selecting the same input directly or through a group enables its own exports.

## Registry acceptance

Run `python3 src/wick/harness/buildx_registry_test.py zig-out/bin/wick` with
Go 1.23+ and the managed runtime. Go builds only the test registry, pinned
in `src/wick/harness/registry/go.mod`. The test downloads the verified BuildKit
release for a disposable home and uses synthetic Basic credentials.

A scratch build runs the registry on guest loopback while other builds push
ARM64 and AMD64 manifests and export and request a registry cache manifest.
The local exporter returns the blobs and manifests to a second registry on
Mac loopback. Wick imagetools verifies authentication, single-source
copy, multiple tags, platform digests and index annotations with the VM stopped.
No public registry receives test images. This checks HTTP loopback only.
Cache retrieval does not establish a cold-worker cache hit. The AMD64 recipe
runs Alpine uname and grep before publishing its result.

## AMD64 execution

BuildKit v0.26.2 runs native ARM64 instructions and dispatches Linux AMD64
RUN commands through its buildkit-qemu-x86_64 helper. Only the builder VM
advertises both platforms. Use --push or an explicit output for foreign
images. Loading and running AMD64 containers in Wick remains unsupported.

The managed launcher downloads the verified release once when the helper
is missing, including upgrades from ARM64-only disks. Restart an already
running launcher after upgrading. For standalone disks run
`zig-out/bin/wick engine provision /absolute/path/cache.ext4 --add-amd64-emulator`.
The helper lives beside the disk as cache.ext4.qemu-x86_64. The launcher
checks its size and digest while loading directly into the builder's
10 MiB initramfs region. The default Wisp region stays at 2 MiB.

Run `python3 src/wick/harness/amd64_test.py zig-out/bin/wick` to check
multi-platform nested shell execution, tamper rejection and cache reuse.
The test pulls Alpine 3.22. Browser and Playwright workloads still need
their own acceptance tests.

## One-time setup

Use the repository Zig toolchain and dtc. Zig builds the
[network library](NETWORK.md#building-with-libslirp) from pinned source.
Building the pinned Linux 7.4 kernel from source uses an existing ARM64 BuildKit
worker. Skip that step if the verified builder Image is already available.
The running builder needs no external Docker daemon.

```sh
zig build kernel-builder -Dkernel-builder="$BUILDKIT_HOST"
zig build wick-client wick-builder -Doptimize=ReleaseSafe
state="$HOME/.wick/builder"
zig-out/bin/wick engine provision "$state/cache.ext4"
```

The [provisioner](../src/wick/builder/provision.zig) creates a private directory,
checks the ARM64 release SHA-256 and installs buildkitd and buildkit-runc
on the disk and the AMD64 helper beside it. It seeds the CA bundle from /etc/ssl/cert.pem. Use
`--archive /absolute/path/to/buildkit-v0.26.2.linux-arm64.tar.gz` for
offline provisioning. Wick's [Zig formatter](../src/wick/runtime/ext4.zig)
writes the binaries, directories and configuration into the image. The sparse
ext4 disk defaults to 16 GiB. Choose `--gib 1` through `--gib 128` at
creation. Existing disks are never overwritten. An upgrade requires a new
disk. Keep this file private and outside any build context.

### Git build contexts

BuildKit v0.26.2 checks for `git version` at worker startup in
`source/git/source.go`. To enable Git sources on the bundled worker,
provision a fresh disk before starting it. Use the updated launcher
so its guest searches `/usr/bin`.

```sh
zig-out/bin/wick engine provision "$state/git-cache.ext4" --with-git
```

Use that disk in place of `cache.ext4` in the launcher command below.
Automatic provisioning keeps the smaller tool set. Existing disks stay
unchanged. HTTP tarball contexts do not require Git.

The [lock file](../src/wick/builder/git-tools.lock) pins Alpine 3.23 main
aarch64 Git, BusyBox, OpenSSH client tools and libraries. Each header
records the APK filename, SHA-256 and byte offset of the data gzip member.
Subsequent rows name regular files in archive order and their installation
paths. Wick verifies the complete package before decoding any member.
It never executes package scripts. For offline use, mirror those exact APKs
and pass `--git-packages DIR` alongside `--archive FILE`. When updating
the lock, verify the APK data hash against the package control record
and check the runtime library set with the disposable disk test.

```sh
python3 -B src/wick/harness/builder_git_test.py zig-out/bin/wick "$archive" "$packages"
```

The test uses Homebrew e2fsprogs, checks a corrupt download, runs
`e2fsck`, and compares installed files and ELF dependencies with the APKs.
Add `--kernel /absolute/path/to/builder.Image` to start a temporary worker
and run `compose build --check` against guest loopback repositories over
Git, smart HTTP and authenticated SSH. It also builds from an SCP-style
Git URL and checks the exported image tag and copied marker file at a
simulated Engine endpoint. The live test needs the Wick launcher, Go
1.26 or newer and OpenSSH client tools. It starts a disposable agent and
passes only its public key to the fixture server.

## Start and select

Run the launcher in its own terminal. The default is two vCPUs and 2048 MiB
while active. Set `-Dbuilder-cpus` and `-Dbuilder-ram-mib` at compile time.
The optional last argument sets idle seconds (2 through 86400, default 120).

```sh
state="$HOME/.wick/builder"
zig-out/libexec/wick-builder zig-out/kernel-builder/Image "$state/cache.ext4" "$state/buildkit.sock"
```

In the project shell, set DOCKER_HOST to the Wick pool's printed Unix URL.
Use a short private socket path (under 104 bytes). Register the Buildx
instance once. Select it per shell so other projects keep their builder.

```sh
state="$HOME/.wick/builder"
docker buildx create --name wick-native --driver remote --driver-opt default-load=true "unix://$state/buildkit.sock"
export BUILDX_BUILDER=wick-native
docker build -t demo:dev .
docker run --rm --pull never demo:dev
docker buildx build --platform linux/arm64 --load -t demo:dev .
docker buildx bake --load
docker buildx du
```

Bake needs a project with tagged ARM64 targets. The remote driver sends
contexts over the BuildKit session. No host tree is mounted in the VM.
The Docker exporter loads into Wick via [images/load](IMAGES.md#buildx-and-bake).
Engine `system df` and image prune cover loaded images separately. Use
`docker builder prune --builder wick-native -a` to reclaim unused build
cache. BuildKit's logical bytes can differ from the APFS space occupied
by the sparse disk. Deleting cache does not guarantee host file compaction.

## Build secrets

Build the Wick client with `zig build wick-client -Doptimize=ReleaseSafe`.
With the pool and builder above, `wick build` checks the Wick endpoint and
requests the Docker exporter and imports the result directly. It uses
BUILDX_BUILDER or defaults to wick-native. Stock `docker build` also works
with BUILDX_BUILDER set. Supply the name of an exported variable or a file
path. Keep the actual value out of command arguments.

```sh
wick build --secret id=access,env=PACKAGE_TOKEN \
  --secret id=auth,src="$HOME/.config/example/auth" -t demo:dev .
```

A Dockerfile can request both sources for just one instruction.

```dockerfile
FROM alpine
RUN --mount=type=secret,id=access,env=TOKEN,required=true \
    --mount=type=secret,id=auth,required=true,mode=0400 \
    test -n "$TOKEN" && test -s /run/secrets/auth
```

[BuildKit secret mounts](https://docs.docker.com/build/building/secrets/)
use the BuildKit session between client and builder. The Engine receives the
exported image via /images/load. No Engine /build implementation, daemon
secret database or runtime secret mounts are involved. Direct builds follow
Buildx source resolution. Check for a nonempty value inside the step when
needed. See [Compose grants](COMPOSE.md#build-secrets) for multi-service use.

Keep secret files outside build contexts or exclude them with .dockerignore.
Any Dockerfile allowed to read a secret can deliberately print, transmit or
copy it into a layer. Avoid shell tracing, ARG and ENV for secret values.
Use trusted builders and Dockerfiles. Changing a secret alone does not
invalidate a cached step. Use `--no-cache` to force fresh authentication.

Run the [secret probe](../src/wick/harness/build_secrets_test.py) with a disposable
two-slot pool, registry access and a named builder. It creates synthetic
credentials and leaves tagged test images and BuildKit cache. It tests
stock Docker, Wick, Compose, missing grants, service isolation, command
output and the contents of exported layers.

```sh
python3 -B src/wick/harness/build_secrets_test.py "${DOCKER_HOST#unix://}" wick-native
```

Run `python3 -B src/wick/harness/compose_platforms_test.py /path/to/wick /path/to/buildkit-v0.26.2.linux-arm64.tar.gz`
to check Compose multi-platform builds offline. It cross-compiles two Go
programs, copies them through an unpinned linked service and runs both
architectures. It inspects the native base image and the application image
loaded by `up --build --no-start`.

## Compose build hosts and limits

Run `python3 -B src/wick/harness/compose_build_hosts_test.py /path/to/wick /path/to/buildkit-v0.26.2.linux-arm64.tar.gz`
with a managed installation and Go available. The fixture provisions a
disposable 1 GiB cache and uses a scratch image to verify the NAT gateway
and repeated IPv4 and IPv6 mappings in the build step’s `/etc/hosts`.
It also checks the size of `/dev/shm` and the soft and hard file descriptor
limits inside the build step. It never connects to the mapped addresses.

Run `python3 -B src/wick/harness/compose_cache_tags_test.py /path/to/wick /path/to/buildkit-v0.26.2.linux-arm64.tar.gz`
to verify tagged cache reuse. The fixture exports two tags and checks the
second tag’s cache hit on a fresh worker with an independent disk.

## Boundaries

Use trusted local builds. The host listener requires an owner-only directory.
libslirp forwards it to the guest's plaintext BuildKit endpoint on
10.73.0.2 port 1234. The OCI worker shares the guest network with build
steps, so those steps can reach the daemon. The VM has outbound networking.
Do not expose the socket to other users or share a disk across trust domains.

Ctrl-C or TERM asks PID 1 to stop BuildKit, unmount the disk and power off.
The host watchdog stops an unresponsive VM after 30 seconds without guest
control traffic. A client connecting during idle teardown can need a retry
while the socket is rebound. After a forced kill, check that the launcher
has exited before removing a stale socket. Existing client connections can
keep the VM awake. See [Compose builds](COMPOSE.md#building-services) for orchestration. Engine /build
and loading directly from Wick's local image tags
as base images remain outside this workflow.

## Live checks

Use a disposable pool and a separately provisioned disposable disk. The
probe isolates Buildx configuration, leaves test images in the pool and
optionally prunes all unused BuildKit cache on that disk. Omit both flags
for scratch-only offline builds with no prune.

```sh
python3 -B src/wick/harness/builder_test.py "${DOCKER_HOST#unix://}" "$state/test.ext4" --registry --prune
```

On Apple Silicon with Docker CLI 29.10.2 and Buildx 0.39.1, stock build,
Buildx, repeated two-target Bake, pinned Alpine RUN and cache mounts passed.
An eight-second RUN survived a six-second idle timeout in a multi-stage
build. A manual prune took Buildx usage from 119.2 MB to zero. The loaded
image still ran with pulls disabled. Two launcher observations were 378 ms
and 337 ms from pending connection to guest readiness, excluding CLI time.

The image transfer worker remembers up to 64 verified gzip diff IDs and
expanded sizes keyed by compressed digest. It hashes each upload, checks
its requested diff ID and budget and still verifies stored content. On a
ReleaseSafe one-vCPU 256 MiB two-slot pool, a Docker export of a scratch
COPY of 32 MiB of zeros produced a 40,448-byte archive. Replaying it by
Unix HTTP POST with Content-Length after one warmup gave median times of
27.64 ms before and 0.92 ms after over ten repeats each. This isolates
redundant inflation on a highly compressible layer. It excludes build,
registry, CLI and container startup time.

### Build cgroup parent

Docker build aliases and Buildx build pass `--cgroup-parent` as the BuildKit
v0.26.2 Dockerfile frontend attribute of the same name. The executor creates
RUN cgroups under the parent in the builder VM (executor/oci/spec.go).
Empty values retain BuildKit defaults. Wick accepts bounded cgroupfs paths
using the container parent validator. Systemd slice syntax and the Buildx
DAP debugger remain unsupported. Run the disposable build workflow with
`python3 -B src/wick/harness/cgroup_parent_test.py zig-out/bin/wick --build`.
BuildKit uses private cgroup namespaces, so the RUN process does not expose
the parent name in its cgroup file.

## Build attestations

Buildx v0.39.1 `util/buildflags/attests.go` and `build/opt.go` define the
string shorthand, per-type overrides and frontend attributes. Use
`wick buildx build --sbom=true --output=type=oci,dest=image.tar .` or
`--push --tag REGISTRY/REPOSITORY:TAG` to retain the SBOM. The `buildx b`
alias and the three Docker build aliases share this path. `--attest`
accepts `type=sbom,generator=IMAGE` and `type=provenance,mode=max`.
Bake (`buildx bake` and `buildx f`) accepts both shorthands, the `attest` target attribute and `--set`
attestation overrides. A disabled attestation replaces an earlier entry
of the same type. Default provenance is minimal and inline-only, unless
`BUILDX_NO_DEFAULT_ATTESTATIONS` disables it or provenance is explicit.

BuildKit v0.26.2 `frontend/attestations/parse.go` selects the scanner and
`exporter/containerimage/writer.go` writes the attestation manifest.
Wick's classic Docker archive loader cannot retain an attested index.
Explicit enabled attestations therefore require a compatible output;
`--load` and Docker archives fail rather than discarding the SBOM.
The managed registry acceptance fixture checks an OCI export's SPDX
statement, Bake overrides, disabled local loads and a Compose registry
push. It needs both pinned kernels and the scanner image.
