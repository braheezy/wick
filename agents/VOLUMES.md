# Persistent named volumes

The opt-in Wick probe uses one dedicated ext4 filesystem on a Virtio block disk.
The guest lists directories under `/image/cache/wick-volumes` at startup. Wick
keeps up to 64 names in memory and waits for guest confirmation before reporting
a new volume or deletion to Docker. Container writes go directly to ext4.
The host holds an exclusive advisory lock through VM teardown and disk sync.

## Official Docker Compose volumes

The [stock Compose fixture](../src/wick/compose/stack.py) uses two fresh
Wick processes with the same disk. Run `wick-compose-stack` with
`--docker-compose` before the kernel and ext4 seed. Docker Compose 5.8.1
creates a project volume and an explicitly named cache together. It mounts
the project data read-only in a second service and uses an external volume
for comparison. After `down`, the second VM verifies label filtering,
recreates the services and reads all three files. After `down -v`, only
the external file survives. A stopped container still pins its volumes.

The [guest](../src/wick/volumes/volume_guest.zig) stores at most 128 labels in 2048
bytes of encoded JSON in `trusted.wick.labels` on the volume root inode.
Linux requires CAP_SYS_ADMIN for this namespace. No file inside the mount
is reserved for metadata. The guest syncs a new labeled directory under
`.creating` before renaming it into the inventory without replacement.
Boot removes an empty staging directory left by an interrupted create.

The [control protocol](../src/wick/volumes/volume_wire.zig) sends 18-byte chunks as
base64 in `1 V T` frames. Each chunk requires a guest acknowledgement
before the next chunk or the final `1 V M <name>` request. The boot scan
sends the same chunks before the associated volume name under individual
inventory grants. Names longer than 24 bytes use acknowledged `1 V N`\nframes of 23 bytes each after any labels. The final 2–24 bytes use the\noriginal create, delete or inventory record. Short names keep the original wire format.
The host validates guest JSON before serving list and inspect results.
Only metadata uses these frames. Container data stays on guest ext4.

## Check disk pressure and clean up

Use `wick system df` for live free bytes and inodes on the shared volume
filesystem. `wick system df -v` adds volume reference counts, images and
containers. `--format json` retains the engine response. The managed
engine adds `VolumeDisk` using the guest's statfs result (Wick control
frame `1 V S`). Individual volume sizes remain unknown.

`wick system prune` prompts before removing stopped containers, unused
networks and dangling images. `-f` bypasses the prompt. `-a` expands
image selection. Image cleanup cannot free this filesystem. For volumes:

- `wick volume rm NAME` removes one unreferenced volume.
- `wick container rm --volumes` removes the container and the attached,
  previously marked anonymous volumes that no other container references.
- `wick volume prune` and `wick system prune --volumes` remove unreferenced
  volumes marked anonymous. Older unmarked volumes are retained.
- `wick volume prune -a` also permanently deletes unreferenced named
  volumes, including database data. Stopped containers still count as
  references. Use `--filter label=KEY=VALUE` on volume prune to narrow scope.

The engine serializes the selection and removals, waiting for each guest
acknowledgment. A `1 V P` request reports the net increase in available
4 KiB blocks during removal. Concurrent writes may affect the measurement.
Fresh managed disks are sparse. Existing files are never auto-resized.

## Creating disks

Wick uses a [Zig formatter](../src/wick/runtime/ext4.zig) for the managed 8 GiB
volume disk, preloaded builder disks and disposable test seeds. It writes
4 KiB blocks, 256-byte inodes, extents, metadata checksums, sparse backup
superblocks and an internal JBD2 journal. Linux owns the filesystem once
mounted. The [publisher](../src/wick/runtime/disk.zig) syncs a private, sparse
file and installs it without replacing existing paths.

The standalone command takes an absolute output path and a size in MiB.
It accepts 16 MiB for replay and multiples of 128 MiB through 128 GiB.
The 768 MiB workspace fixture reserves 147,456 inodes. The engine's volume
attachment limit is still 8 GiB. Builder disks have their own limits.

## Run the stock CLI checks

Use an Apple Silicon Mac with the Wisp kernel, Docker CLI and Python 3.
The service case also needs [the NAT backend](NETWORK.md) and
registry access. Create an empty seed once in a new private directory.
The test copies the seed and discards its working disk on exit.

```sh
work=$(mktemp -d /private/tmp/wick-volumes.XXXXXXXX)
mkdir "$work/stage" "$work/store"
zig run src/wick/runtime/disk.zig -- "$work/empty.ext4" 16
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Dwick-volumes=true -Dwick-nat=true -Doptimize=ReleaseSafe -- \
  zig-out/kernel/Image --volumes-service "$work/empty.ext4"
```

Omit `-Dwick-nat=true` and use `--volumes` for the offline fixture or
`--volumes-pull` for Alpine without the HTTP service. These run four Wick
processes against the same disk. The service case adds a fifth process after
the writer exits. Two successive services read the file over a read-only mount.
Each service runs with 32 MiB of memory, half a CPU and a 12-task limit.
Both the Mac HTTP client and guest wget via exec must receive the saved bytes.
Checks also cover invalid disks, locking, in-use deletion, unsafe targets,
volume recreation and cleanup. Alpine exercises deletion with a symlink
pointing at another volume.

## Two-service check

Use the same seed and directories from the stock CLI checks.

```sh
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Dwick-volumes=true -Dwick-nat=true -Doptimize=ReleaseSafe -- \
  zig-out/kernel/Image --pair-service "$work/empty.ext4"
```

The service phase boots a [pair](DETACHED.md#two-detached-services) and
reads the earlier inventory. The published frontend relays requests to
`db:8080`. The backend creates a volume on first use and writes a file.
Its replacement mounts the volume read-only. The test checks the HTTP body
after replacing each service, swaps the publishing slot, rejects a second
publisher on the same host port and checks listener and disk release after shutdown.

The primary owns one inventory and one pending mutation. PID 1 scans
before PAIR. During the session it defers a crossing mutation until the
outstanding service frame is acknowledged. The host routes completion to
the requesting slot and responds with `1 A V` or final STOP. During a
mutation, ping and container list remain available. Other requests can
receive HTTP 409 until the guest confirms the change.

## Keep a disk between manual runs

Copy the seed **once** to a new path outside the staging and image directories.
Keep the working disk private. Supply a trusted, writable regular file from
16 MiB through 8 GiB with a length divisible by 4096. Wick checks the
superblock magic and leaves formatting and resizing to the operator.

```sh
cp -n "$work/empty.ext4" "$work/data.ext4"
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Dwick-volumes=true -- zig-out/kernel/Image \
  "volumes=$work/data.ext4" "store=$work/store"
```

In a second shell export the printed `DOCKER_HOST` for this session.

```sh
docker volume create persist
docker run --rm -v persist:/data alpine sh -c 'echo hello >/data/value'
docker run --rm --mount type=volume,source=persist,target=/data,readonly alpine cat /data/value
```

Wait for VM release. Repeat the build command with the same disk, update
`DOCKER_HOST` and run the reader again. Only orderly shutdown has been tested.
A failed filesystem mutation can require a restart to refresh the inventory.

Use [serve mode](DETACHED.md#sustained-sessions) to keep the disk mounted
across more than two starts. For the longer HTTP check, substitute
`--serve-service` for `--volumes-service`. It holds the first published service
for 125 seconds, then reuses the same port and volume across eleven more
services before SIGTERM and the remaining disk checks.

## Scope

- A container accepts up to eight [mounts](COMPOSE.md#service-mounts).
  The session deduplicates missing names and checks inventory capacity before
  requesting directory creation. The guest confirms each name separately.
  A failure cancels the container create and preserves confirmed volumes.
  Use trusted images while isolation work is pending.
- Names are 2–255 ASCII characters starting with an alphanumeric character.
  Subsequent characters can also include dot, underscore and hyphen.
- Targets are absolute directory paths up to 256 bytes and 16 components.
  Target paths cannot traverse symlinks. Before attaching binds, Wick
  copies regular files, directories and symlinks from an image directory
  into an empty volume unless `volume-nocopy` is set. The copy supports
  64 directory levels including the root. A failed copy marks the volume
  incomplete. Recreate the affected volume before retrying. Native [Compose](COMPOSE.md#service-mounts)
  assigns a random local volume name to each anonymous mount. A
  [project bind](PROJECTS.md) can coexist with named and anonymous volumes.
- New volume roots begin with guest UID and GID 65534. For a private image
  entrypoint, an empty writable volume with the original 0700 permissions
  inherits the empty target directory’s mode and ownership on first use.
  Populated volumes retain their metadata. Docker volumes allow execution and disable
  device nodes and setuid. Host binds keep their execution restrictions. Read-only mounts also reject writes.
- Use `docker volume create`, `ls` with optional label filters, `inspect`
  and `rm`. First use can create a missing volume. Pools allow creation
  and removal while unrelated services run. Remove all referencing
  containers before deletion. Serial sessions must also be idle.

## Adapted Wick baseline

One ReleaseSafe service run with Docker CLI 29.10.2, Linux 6.12.121-wisp,
a 16 MiB disk and Alpine digest
`sha256:ca854714302d4ae20c984954864dd1e314230ddbf2164d78300429d975f9c306`
produced these end-to-end timings. Each row includes CLI startup and exec
after three warmups. The harness prints raw nanoseconds and checks the
last write with `cmp`.

| Command inside the warm writer | Samples | Median | p95 |
| --- | ---: | ---: | ---: |
| `true` | 30 | 12.70 ms | 13.27 ms |
| `dd` copying 919,296 bytes from BusyBox with `conv=fsync` | 5 | 13.89 ms | 14.27 ms |

The five-sample p95 is the maximum. This small overwrite includes process
startup and guest sync. It cannot establish sustained throughput, power-loss
durability or relative performance against Kiri.

A ReleaseSafe repeat with the cgroup-enabled kernel measured 13.81 ms
median and 14.67 ms p95 for exec, then 14.72 ms median and 15.30 ms p95
for the synced write. The timed writer had no limits in either run. The
subsequent HTTP services had explicit limits. These separate runs do not
isolate the cause of the timing difference.
