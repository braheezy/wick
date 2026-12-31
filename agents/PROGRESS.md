# Wick CLI progress

Wick should answer three questions during long operations. What is running,
what is waiting and what can I use when it finishes? Keep scrollback useful
after the process exits. Use an inline region, leave the cursor visible,
avoid raw input and preserve the shell's screen. Revisit libvaxis if
interactive navigation or complex text layout becomes necessary.

## Output contract

- Auto selects inline output for an interactive stdout, plain output for
  pipes and dumb terminals. Respect NO_COLOR and Wick's color setting.
  Compose accepts `--progress` with auto, tty, plain, json, quiet or none.
  Tty forces inline output. None aliases quiet. Plain keeps action
  lines for scripts. Quiet suppresses progress while preserving service logs.
  JSON emits one object per line. Diagnostics belong on stderr.
- Dry runs describe intent. Live actions begin at dispatch and complete only
  on a response. Show dependency gates, cache hits, retries, elapsed time
  and published loopback endpoints. A started service may still be unready.
  Keep failures visible. Collapse success before foreground logs.
- Use the same stable service color in progress and logs. Never rely on
  color alone. Fall back to a short display in narrow windows. Avoid
  control bytes from project metadata, credentials and command arguments.
- Byte counters describe image transfers and individual layers. Distinguish downloading from
  verification and container preparation. Show a percentage only with a
  measured total. Guest extraction needs a separate guest progress source.
  Do not infer it from the registry transfer.

## Delivery order and acceptance

1. Send structured lifecycle events from the executor and parallel workers.
   One synchronized reporter consumes them. Use fixed storage for active
   rows and coalesce redraws. Join workers before finalizing the display.
2. Render an inline ANSI region with elapsed time and activity indicators.
   Bound redraw frequency, row count and width. Leave a durable summary.
3. Parse Docker Engine v1.52 ImageCreate JSON messages incrementally, including
   split reads, cached layers, byte counts and late errors. Cover authenticated
   pulls too. Report guest extraction separately during container start.
4. Expose Compose dependency waits, endpoint hints, aligned logs and graceful
   shutdown. Check WordPress with MariaDB across successive foreground runs.
5. Reuse the reporter for engine startup and BuildKit. Keep build diagnostics
   intact. Add vertex-level updates where BuildKit reports them.
6. Test rendered frames, no color, resize, pipes, JSON, quiet mode, cancellation
   and failed startup. Compare plain output with existing script fixtures.
   Keep terminal tests separate from managed VM checks.

The initial implementation favors synchronous event delivery with a mutex
and a timer for terminal painting. It needs no unbounded queue or heap per
frame. If a slow output sink delays workers measurably, introduce a bounded
queue with backpressure for transitions and replaceable byte samples.

## Current implementation

The [startup and failure sketches](PRIOR_ART.md) guide the inline view.
On larger terminals, Runtime, Images and Services group operations by type.
On short terminals, failures and active operations take precedence over
completed work. Image and service labels can coincide without sharing a row.

Compose records the consumers of each shared health or completion check.
The terminal shows up to three of them and a count of additional services.
When a check fails the affected services say which dependency blocked them.
The CLI suggests a log command only for a retained container. Rollback
stops the failing container and keeps its logs for inspection. The service row shows
the last failed attempt and the retry threshold while waiting. On failure
the reason remains visible after rollback, for example

```text
◆ demo  Failed  1.2s
  ✗ db       Health check failed
    └─ Timed out after 500 ms (2/2 failed)
  ○ api      Blocked by db
```

The guest discards probe output. Only the probe result and numeric
counters cross the guest boundary. A command returning 124 is distinct
from a probe stopped by its deadline.

When a replacement starts successfully, the startup summary reports a
recreation count on wide terminals and keeps up to three reasons in
scrollback, including after a successful `--wait`. It reports the first
applicable reason in planner order. A selected PID namespace owner may
require a sidecar to be replaced even if its configuration is unchanged.

After startup, `GET /wick/compose/v1?resources=1` returns running native
Compose containers, excluding pending restarts. The CLI matches exact IDs
from this run, so `--no-recreate` reflects the mounted volumes even if the
file changed. The guest confirms creation per named volume. Only new
containers can contribute creation or first bridge membership to this run.
Kept and resumed containers contribute reuse. Shared volumes appear once,
with creation taking precedence. Bind paths stay out of this response.

The terminal reserves up to four lines for resources, including an overflow
count. JSON emits every resource before the endpoint hints. On engines that
reject the query the CLI tries the planning snapshot for ports and counts.
Missing summary data never prevents log attachment.

To exercise creation, reuse, resume, changed configuration and disabled
networking against a disposable engine with Alpine available, run
`python3 -B src/wick/compose/startup_resources_test.py /path/to/docker.sock --wick zig-out/bin/wick`.

[report.zig](../src/wick/progress/report.zig) serializes CLI events.
[terminal.zig](../src/wick/progress/terminal.zig) holds up to 16 recent rows
and prioritizes active operations on short displays. The timer reads the
terminal dimensions on each redraw. ECMA-48 cursor movement and erasing
keep the display inline. On completion the renderer releases the terminal
before foreground log streaming begins. Ctrl+C starts a new stop display.

Foreground `up` and standalone `logs` select prefix styles independently
for stdout and stderr before opening the streams. The widest selected
service and replica label sets the terminal column. Progress and logs
use the service name as the color key across replicas. A redirected
stream keeps the plain ASCII prefix even when the other stream is a TTY.
`--no-color` disables Wick's colors while retaining terminal alignment.
`--no-log-prefix` leaves the payload untouched. The JSON event format is
also available with `wick compose --progress=json logs`.

### Interactive log filtering

Use `wick compose up --log-filter` or `wick compose logs -f --log-filter`.
Type a command and press Enter. `/?` lists attached services, `/db` shows
every replica of the service named db, and `/` restores all services.
An unknown name leaves the selection unchanged. Ctrl+D on an empty line
closes the filter and restores all services. Ctrl+C keeps its usual meaning.

The option requires terminal input and output and auto mode.
Wick reads commands in normal line mode. The log poll loop drains hidden
streams without buffering or replaying them. Filtering takes effect on
the next logical line independently for each replica and output stream.
No input is forwarded to the containers. Without the option Wick never
polls stdin while following logs.

[The pull decoder](../src/wick/progress/pull.zig) accepts partial messages
and verifies the final digest record. Each image has a bar spanning all
missing compressed layers. The engine predicts the total from the manifest
and local blob sizes, counting duplicate digests once. It corrects the total
as layers open, including cache hits from concurrent pulls and bytes received
before a retry. These predictions never replace digest verification.
Registry metadata and guest extraction are excluded.

After 250 ms the renderer can show average bytes per second since the first
uncached layer started and round remaining seconds up. Narrow displays drop
details first. The default bar shows one cell per layer beside the overall
byte percentage. Use `--progress=json` for layer IDs and exact byte counts.
Older engines fall back to per-layer bars.

For UI development, run `wick compose pull --preview` from any directory.
This hidden flag simulates two concurrent downloads for about 12 seconds,
without reading a project, contacting the engine or modifying the cache.
Redirected output skips the delays.

The bar follows manifest order. On 256-color terminals, amber marks active
layers, teal marks completed downloads, muted blue marks cache hits and
gray marks waiting layers.
In `[▒█▄·]`, the first layer was cached, the second pulled, the third is
half downloaded and the last is waiting. Block height follows received
bytes. Only a completed layer gets a solid block. Long
manifests use a sliding window with arrows at clipped ends.

Container creation shows elapsed time during host preparation. During
start, the service row shows **Extracting** with uncompressed tar bytes
processed, total bytes and average rate. The guest counts the apply pass
once, including tar headers and padding. It excludes the whiteout scan
and Wick record headers. Only a verified final sample contributes to the
extracted total. This is archive input, so the number can differ from
both registry traffic and disk usage. Reusable guest bases skip the bar.

### BuildKit steps

Wick counts distinct BuildKit vertices per target. The live row shows
completed, active and cached steps. When space permits, each active step has a
header such as `#6 Running  [3/5] RUN npm ci`. Known commands use a
fixed prefix. Other steps show a task description to keep expanded
arguments out of the header. The fraction comes from BuildKit's stage
position and is omitted when unavailable.
More steps may appear during a build, so the display omits a percentage.
The final summary retains the observed step and cache counts.

JSON build progress adds a `build` object with a solve-local step number,
state, operation, task, position and counts. A zero position means BuildKit
provided no usable stage fraction. Cached steps count toward completion.
The tracker stores up to 16,384 vertices per solve. Later updates to tracked
vertices set `limited` if additional vertices were skipped. Operation labels
come from a fixed vocabulary to avoid exposing Dockerfile arguments.
When stdout and stderr are interactive, up to four concurrent steps
per target each retain three recent lines in the live frame. The timer
refreshes the frame independently of log volume. Successful steps collapse
and failed steps keep their tail when space permits. Unmatched logs and
diagnostics still go to stderr. Use `--progress=plain` for full logs.
Each solve buffers up to eight partial lines of 8 KiB by step. A ninth
active step flushes a fragment before reusing its buffer.
Plain and redirected logs retain the original bytes.

```sh
wick compose up
wick compose --progress plain up -d
wick compose pull --progress=json
wick compose pull
wick pull alpine
wick compose build --progress=quiet
NO_COLOR=1 wick compose up
```

JSON progress uses `action`, `name`, `replica` and `phase`. Layer events
include the short layer ID in `layer` and byte counts in `current` and
`total`. A zero layer total means unknown. Wick requests the ImageCreate
extension with `X-Wick-Pull: aggregate`. Only opted-in responses include
`wickTransfer`. The CLI exposes it as `transfer` with image byte counts
`downloaded` and `total`, one-based `layer`, `layers` and the number of
cached layers observed so far in `cached`. A fully cached image transfers
zero bytes. The CLI adds `estimate.remaining`, `bytes_per_second` and
`eta_seconds`. Unavailable estimates are null.

For `action=extract`, `phase=progress`, the `name` and `replica` identify
the service instance. `current` and `total` count uncompressed bytes. These
events appear between start dispatch and its response. An image shared
by multiple containers reports extraction only for the launcher doing
the work. Updates are best effort. Older engines and guests fall back
to elapsed time. Use service health checks to determine readiness.

Foreground `stdout` and `stderr`
events carry base64 in `detail`. Decode each chunk before joining the
bytes for a service, replica and stream. Endpoint events contain a
loopback address in `detail`. HTTP schemes are hints based on guest ports,
not application health checks.

In color terminals identified as iTerm2, WezTerm, Ghostty, VS Code, Warp,
Kitty or Windows Terminal, Wick wraps the visible HTTP(S) URL in an
[OSC 8 hyperlink](https://github.com/xtermjs/xterm.js/blob/5.5.0/src/common/InputHandler.ts#L2829-L2847).
Only a fixed scheme, loopback IP and numeric host port enter the link.
Unrecognized terminals, tmux, screen and monochrome output keep the visible
URL. Non-web ports remain plain addresses. JSON contains no link escapes.

For `action=dependency`, `name` identifies a consumer and `dependency`
identifies the service it needs. Each consumer receives a separate event
even when the terminal groups them. Health and completion events identify
the replica checked. The `retained` field indicates whether its container
survives startup rollback. Replacement create and start events include
`reason` with a value of `pid_peer`, `forced`, `image`, `configuration`
or `unavailable_root`. Ordinary creates leave this field empty.

For `healthy` and `ready` events, `probe` is optional. A `progress` event
reports a retry. A `failed` event can carry the final result. For
`reason=probe`, `failures` is the consecutive failure count and `retries`
is the threshold. `exit_code` and `timeout_ms` are mutually exclusive.
Both can be null for a legacy guest. Other reasons are `disabled` for
a missing required check, `stopped` for a container that is no longer
running, and `busy` for a second subscriber. Plain output preserves the
action lines and sends failure details to stderr.

Run the socket and pseudo-terminal tests without an engine or registry.

```sh
zig build wick-client wick-quality lint wick-compose-test
python3 -B src/wick/harness/progress_test.py zig-out/bin/wick
python3 -B src/wick/harness/log_filter_test.py zig-out/bin/wick
```
