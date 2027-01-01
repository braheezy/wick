# Wick image management

Use a private store directory on local disk. Wick sessions and standalone
pulls take a nonblocking exclusive advisory lock on the directory. Keep
the stage separate and disposable. The store survives a clean restart.
Never modify an open blob in place. Launch and export map immutable files.
Wisp has no registry, image or Docker responsibilities.

## Live acceptance

Start the [service pool](DETACHED.md#configurable-service-pool) with
`zig-out/kernel-stream/Image`, `slots=2` and an explicit store. Use a
disposable pool and its printed socket path. The probe pulls Alpine, uses
the tag `wick-probe/local:dev` and retains cached blobs.

```sh
python3 -B src/wick/harness/images_test.py "${DOCKER_HOST#unix://}"
docker pull nginx:alpine
docker run --rm --pull never --entrypoint /usr/sbin/nginx nginx:alpine -v
docker pull networkstatic/iperf3
docker run --rm --pull never networkstatic/iperf3 --version
```

On Apple Silicon, Linux 6.12.121-wisp, ReleaseSafe, one vCPU, 256 MiB
and Docker CLI 29.10.2, both version commands passed. These probes exercise
extraction and execution. HTTP service readiness and throughput remain
separate benchmarks. The previous nginx pull failed at the 16 MiB limit.
The 103,137,280-byte iperf3 layer initially caused a guest OOM kill.
Releasing consumed pages on the second extraction pass fixed that case
at the same RAM size. Simultaneous large extractions can still exhaust RAM.

The CLI listed, filtered, inspected, tagged, saved, removed and loaded an
Alpine image. The probe checked gzip and plain layers, config ID preservation,
runs by tag and short and full ID, and sibling progress during a stalled
upload. Separate checks ran a saved and reloaded tag after restart, pulled
and ran by manifest digest, distinguished Dev and dev on APFS, and shut
down with a partial chunked upload. One Alpine pull took 234 ms for auth
and 1,520 ms for registry and verification. Its immediate repeat took
168 ms combined. Network timings are individual observations.

Warm direct API timings include a new Unix connection and reading the
response in Python. They exclude CLI startup and JSON decoding. Three
warmups preceded 30 measurements per route in the same small store.
The second run included the metadata cache and revised layer preparation.

| Operation | Initial median / p95 | With cache median / p95 |
| --- | --- | --- |
| List | 2.120 / 2.492 ms | 0.060 / 0.072 ms |
| Inspect by tag | 1.852 / 2.257 ms | 0.062 / 0.068 ms |

## Storage and concurrency

- Docker Hub anonymous pulls accept short names, namespaces, Docker Hub
  prefixes, tags and SHA-256 selectors. Validate the requested root digest
  before selecting a Linux ARM64 manifest. A config digest identifies the
  Docker image. The selected manifest digest identifies a prepared base.
- Docker CLI 29.10.2 `cli/command/image/pull.go` and Engine API v1.52
  `ImageCreate` support explicit `--platform` pulls through `image pull`
  and `pull`. Wick accepts `linux/arm64` and `linux/arm64/v8`, including
  `DOCKER_DEFAULT_PLATFORM`. Other platform selectors are rejected before
  registry access. Verify both clients with
  `python3 -B src/wick/harness/image_pull_platform_test.py zig-out/bin/wick`.
- Registry layers stream through a 64 KiB file buffer with SHA-256 into an
  atomic temporary file. A 64-entry per-registry cache recognizes verified
  files by digest, size check, inode, mtime and ctime. A cold preparation
  independently hashes the mapped blob and checks the uncompressed diff ID.
  For a raw layer the descriptor and diff ID cover identical bytes. A
  single hash verifies both. The host inflates gzip into 128 KiB chunks,
  hashes and writes them directly to the unpublished archive, then fills
  each length field after checking the trailer and diff ID. The guest
  makes two bounded passes per layer for whiteouts and file extraction.
  Both passes verify the diff ID through the final padding byte before the
  launcher can publish a ready marker. The managed engine keeps extracted
  trees and writable overlays on a [separate disk](DETACHED.md#image-base-lifetime).
- Updating a reference is the commit point. Failed uploads can leave
  unreferenced content, never a partially written tag. Existing lowercase
  reference paths remain compatible. Uppercase tags include a case mask.
  Re-pull legacy uppercase tags into a fresh store.
- List and inspect read metadata only. The lifecycle owner caches eight
  successful responses up to 64 KiB each (256 KiB for disk reports). A directory change or mutation
  invalidates cached responses. During pooled transfers caching is suspended.
  Lookups for IDs and cold inventories scan a bounded directory.
- Registry pulls validate all layer sizes before fetching the first layer.
  The registry path supports up to 32 layers with signed 64-bit OCI sizes
  and no separate total byte limit. Zlib receives up to 128 KiB at a time.
  Docker Engine API v1.52 ImageCreate streams newline-delimited JSON with
  short layer IDs, download byte counts and completion after verification.
  Lookup failures retain HTTP status codes. Once streaming begins, failures
  end the stream with `errorDetail.message` and `error`. The native client
  requests only the digest with `X-Wick-Pull: digest` to bound its response.
  The [unpacked limits](DETACHED.md#image-base-lifetime) follow
  the root disk capacity for managed engines and guest RAM for tmpfs probes.
- The pool admits eight concurrent pulls or one exclusive archive worker.
  Pulls and loads share a bounded FIFO. A create rechecks its digest after
  preparation. Shutdown interrupts client sockets and joins workers before
  closing the store. Registry pulls time out after 120 seconds without
  progress. Authentication, metadata and layer bytes refresh the timer.
  Queued pulls start the timer after admission. Serial serve still processes transfers synchronously.

## Disk usage and pruning

Point DOCKER_HOST at the intended Wick Unix socket.

```sh
docker system df
docker system df -v
docker system df --format json
```

[Engine v1.52 disk usage](../src/wick/images/disk_usage.zig) groups named and
container-pinned images by config ID. Size is the union of their stored
config and layer descriptors. Shared size counts bytes also referenced by
another image ID. Reclaimable size includes each blob once if no occupied
container needs it. Created and exited containers still pin images.
Descriptor sizes assume intact content. Missing or altered layer files
require a separate integrity check.

Both formats use one metadata scan on a cache miss. No layer payload or
guest tree is read. The image cache key includes the occupied manifest
IDs and their multiplicity. Wick renders live container and named volume
counts and links separately. The managed engine adds [volume filesystem capacity](VOLUMES.md#check-disk-pressure-and-clean-up). Per-container writable bytes and individual volume sizes are unmeasured.
The CLI can display zero totals for these categories. Individual volume
sizes use -1 for unknown. Build cache is empty. Only the default and
`verbose=0` or `verbose=1` queries are supported.

The read-only Wick endpoint previews both prune modes and includes
unreferenced content, manifests and prepared host archives.

```sh
curl --unix-socket "${DOCKER_HOST#unix://}" http://localhost/wick/images/usage
```

| Field | Meaning |
| --- | --- |
| StoreBytes | Logical bytes of stored manifests, configs and layers counted once per digest |
| ArchiveBytes | Logical bytes of prepared host archives in the current session |
| DanglingBytes | Candidate bytes for `docker image prune` |
| UnusedBytes | Candidate bytes for `docker image prune -a`, including dangling bytes |
| References / UnusedReferences | Total names and the subset eligible for removal with `-a` |

`wick rmi`, `wick image rm` and Docker's ImageDelete endpoint remove the
requested name. Another alias keeps the image intact. A created, running
or stopped container protects its base's final alias, even with force.
After the last reference is removed, Wick immediately deletes that image's
idle prepared archive and verified manifest, config and layer blobs that
no remaining name or occupied base needs. A later pull can reuse shared layers.
Other dangling data stays available until an explicit prune.

ImageDelete returns the Engine v1.52 array of Untagged and Deleted records.
The Wick extension SpaceReclaimed on the Untagged record reports logical
bytes released by this request. A response from an older engine has no
byte count. Default prune keeps every reference, including digest selectors. **Prune with -a also
removes named images unused by containers.** Both modes keep created,
running and stopped containers' bases, even when a tag has moved. Aliases
with the same config ID and shared blobs stay protected. Neither mode
touches volumes, binds, guest writable layers or the build cache.

The [collector](../src/wick/images/Prune.zig) implements Engine API v1.52
`POST /images/prune` with the CLI's dangling and until filters. Unsupported
filters such as label return 400 before deletion. It validates the
reference graph, then unlinks eligible names, idle prepared archives and
unreachable blobs in that order. Other files, symlinks and multiply linked
blobs are skipped. Candidates must hash to their filenames. The preview
trusts descriptors for named images and can overestimate if those files
are corrupt. A malformed reference or unreadable manifest aborts planning.
After an interrupted sweep, run prune again. Removed names stay removed.

Docker CLI 29.10.2 sends separate container, network, image and build
requests for `docker system prune -af --filter "until=120h"`. Each request
evaluates its own cutoff. Wick accepts whole Unix seconds and integer
duration components (h, m, s, ms, us, ns). It removes eligible created and
exited containers first, then unused bridges and unused images. Image age
comes from UTC config creation time at whole-second precision. Unknown dates
and images in the cutoff second survive. Orphan files use modification time.
The engine reports zero container bytes and no engine-owned build cache.
Volumes and the separate BuildKit cache remain intact.

SpaceReclaimed counts logical blob and archive lengths. It excludes small
reference files, filesystem metadata and guest RAM. APFS snapshots, file
clones and allocation rounding can change the actual free-space delta.
The Wick preview reports image storage only.

The pool snapshots pins on the lifecycle thread and performs the scan
on its image transfer worker. Concurrent image work, Compose snapshots
and new creates can receive 409. Running services continue. Preparation
or a pending transfer blocks admission. Shutdown cancels work between
files and hash chunks and joins before closing descriptors. The owner
invalidates removed bases before responding. Serial serve runs inline.

### Verification

Use an empty disposable two-slot pool and a single-tag Linux ARM64 Alpine
Docker save tar from another store. The [probe](../src/wick/harness/prune_test.py)
intentionally removes images from the target pool.

```sh
python3 -B src/wick/harness/prune_test.py "${DOCKER_HOST#unix://}" "$work/store" "$work/stage" "$archive"
```

On Linux 6.12.121-wisp with one vCPU and 256 MiB, the probe verified
two configs sharing layers, creation, running exec, an exited container
after tag replacement, a stalled load, repeated prune and reloading after
eviction. The last release reclaimed 13,152,309 logical bytes. Independent
file counts agreed with the usage preview. A competing standalone pull
failed to acquire the store lock.

In ReleaseSafe with one tagged Alpine image and no prepared archive, three
warmups and 30 Unix socket samples gave these median / p95 times in ms.
The initial scan used 20 MiB of scratch space. The revised scan starts
with 512 KiB and retries only planning with 20 MiB on exhaustion.

| API operation | Initial | Revised |
| --- | --- | --- |
| GET /wick/images/usage | 1.846 / 1.920 | 0.205 / 0.229 |
| POST /images/prune with nothing to delete | 1.842 / 1.896 | 0.202 / 0.212 |

### Image speed probe

Use the three cached images from live acceptance and an idle, disposable
two-slot pool. Add `--df-only` to skip container creation.

```sh
python3 -B src/wick/harness/image_speed.py "${DOCKER_HOST#unix://}"
```

The [probe](../src/wick/harness/image_speed.py) times full HTTP reads on new Unix
connections and separate Docker CLI processes. On Apple Silicon with
ReleaseSafe, one vCPU, 256 MiB and Docker CLI 29.10.2, a synthetic store
of 512 distinct Alpine configs sharing one 4,209,212-byte layer reported
4,549,582 bytes total. The first summary took 37.7 ms and populated both
formats. Median summary and verbose times were 0.106 and 0.097 ms over
101 requests each. The verbose response was 100,483 bytes. CLI medians
over 11 invocations were 15.8 and 19.8 ms. After removing one tag, a
cold verbose request took 32.0 ms and returned 511 images.

Rotating three images through two slots forced repeated preparation and
extraction. Each cell is the median of six stock CLI launches in ms with
`--pull never --rm --entrypoint /bin/true`. Both builds used the same
local store and guest settings. These small samples include process startup
and scheduling noise. They measure complete launches. The probe does not time hashing and
extraction independently.

| Image | Before | After |
| --- | ---: | ---: |
| networkstatic/iperf3 | 396.3 | 312.1 |
| nginx:alpine | 268.3 | 217.9 |
| alpine | 65.9 | 63.5 |

## Buildx and Bake

Use the [Wick-managed builder](BUILDER.md) or a separate running BuildKit
builder as described below. The builder executes the Dockerfile
and owns its cache. Wick receives the Docker exporter tar via Engine v1.52
`POST /images/load`. Its minimal `GET /info` reports the Wick driver and
an empty DriverStatus so Buildx selects the Docker importer. Wick has no
embedded build daemon or OCI-only importer.

With a Docker context pointing to a separate ARM64 engine, create a named
builder once. Keep DOCKER_HOST pointed at the disposable Wick pool for
the builds. The pinned image below is moby/buildkit v0.26.2.

```sh
image=moby/buildkit@sha256:de10faf919fc71ba4eb1dd7bd6449566d012b0c9436b1c61bfee21d621b009aa
docker buildx create --name wick-export --driver docker-container \
  --driver-opt "image=$image" --bootstrap "$BUILDER_CONTEXT"
python3 -B src/wick/harness/buildkit_test.py "${DOCKER_HOST#unix://}" wick-export
```

For a local ARM64 Dockerfile or Bake project with explicit tags and
Linux ARM64 targets, the stock commands are

```sh
docker buildx build --builder wick-export --platform linux/arm64 --load -t demo:dev .
docker buildx bake --builder wick-export --load
docker run --rm --pull never demo:dev
```

The [live probe](../src/wick/harness/buildkit_test.py) compiles the repository's command
fixture and builds a local FROM scratch image with COPY and ENTRYPOINT.
It changes one file, then twice loads two Bake targets that share a 4 MiB
layer. It verifies the resulting file content, multiple tags, shared
bytes, config IDs and launches by BuildKit manifest digest. It leaves the
randomly named test images in the disposable store. Verified on Apple
Silicon with Docker CLI 29.10.2, Buildx 0.39.1, BuildKit 0.26.2 in a
separate Colima VM and a two-slot ReleaseSafe Wick pool. The optional `--registry` probe also passed. It uses an
Alpine base pinned by digest, copies a file with RUN and reads the
result from Wick by tag and manifest digest.

Overlapping imports wait in arrival order using the existing 32 KiB
client buffers and socket backpressure. A two-slot pool admits one active
and six waiting uploads. Two client slots stay available for other work.
Queued uploads have a 120 second deadline. The active transfer retains
its 30 second socket deadline. A full queue returns 503. Each target
publishes separately. Within one archive Wick checks all aliases and
capacity before renaming staged reference files. Each rename is atomic.
Readers can observe intermediate names, and a crash can interrupt the
sequence. A rename failure triggers best-effort rollback. A live test
stalled seven loads. An eighth received 409, disk usage remained available
and shutdown closed all seven sockets.

## Limits and next checks

The catalog supports 512 references and scans up to 32,768 directory
entries. Prune before reaching the scan limit. List and inspect size
describes config and layer bytes. Docker's optional manifest-level usage
fields are unavailable.

The archive endpoint accepts an uncompressed Docker save tar with up to 32
manifest.json records, 32 distinct tags total, 255 tar entries and up to
32 raw or gzip layers per image. All records must pass validation before
any tag is published. Multiple names and bare repositories select tags for
export, grouped by manifest digest. Shared config and layer blobs are
written once.
Expanded layers use the same
[session budget](DETACHED.md#image-base-lifetime) as launch. Wick streams BuildKit exports and
image loads in 64 KiB chunks. The engine stages uploads in an unlinked
temporary file and maps the completed archive read-only. Allow temporary
disk space for the tar alongside the image cache. The socket transfer
deadline is 30 seconds. Image save still buffers up to 132 MiB in memory.
The loader checks hashes and platform, then
preserves the original manifest when a single indexed manifest agrees
with every verified descriptor. Plain Docker save input gets a local OCI
manifest. Config IDs survive a round trip. Wick save can change manifest
digests and annotations. Untagged images and ID-only export are outside
the current archive representation. Layer filesystem semantics
are checked at launch. Guest hard links require regular-file targets
already present under the root, with no symlink traversal.

Next compare cold and cached rebuilds with equivalent builders. Keep
multi-platform and OCI-only archives, other registries, push and
authenticated pulls outside the compatibility claim until tested.
