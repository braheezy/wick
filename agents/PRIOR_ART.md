# CLI presentation prior art

Research notes, December 2026. Docker Compose is the baseline for Wick's CLI presentation. Its in-place progress rows, status indicators, elapsed times, and transition into attached logs already work well.

## Docker and Compose discussions

| Upstream discussion | Design implication |
| --- | --- |
| [Compose #13757](https://github.com/docker/compose/issues/13757) | Compact pull output can obscure stalled transfers. Show aggregate progress and expose layer details when needed. |
| [Compose #10194](https://github.com/docker/compose/issues/10194) | Large projects overwhelm terminal space and disrupt scrollback. Adapt detail to terminal height. |
| [Moby #10894](https://github.com/moby/moby/issues/10894) | Users request aggregate transfer progress, speed, remaining bytes, and ETA. |
| [Compose #5960](https://github.com/docker/compose/issues/5960) | Parallel pulls should distinguish cached images from newly downloaded images. |
| [Compose #6026](https://github.com/docker/compose/issues/6026) | Automation and AI coding tools benefit from controllable progress verbosity. |

These discussions include historical and resolved issues. Compose already supports automatic, TTY, plain, JSON, and quiet rendering modes in its [CLI implementation](https://github.com/docker/compose/blob/main/cmd/compose/compose.go).

## Projects to study

- **Dagger.** The strongest architectural reference. Its [original terminal UI](https://dagger.io/blog/dagger-0-6-0/) visualizes parallel and nested operations as a dependency graph and preserves output in scrollback. Its [2026 redesign](https://dagger.io/changelog/new-tui/) uses native terminal scrollback, clickable links, text selection, and incremental repainting. [Interactive inspection](https://dagger.io/blog/dagger-0-12/) allows users to focus on individual operations and logs.
- **nerdctl.** The strongest image-pull reference. Its [pull output](https://github.com/containerd/nerdctl/discussions/4495) displays manifest and layer relationships, cached content, transfer progress, elapsed time, total transferred bytes, and throughput.
- **Process Compose.** Its [terminal UI](https://f1bonacc1.github.io/process-compose/tui/) presents process status, health, and logs, with a [dependency graph](https://f1bonacc1.github.io/process-compose/graph/) available in multiple formats.
- **Tilt.** Its [presentation design retrospective](https://blog.tilt.dev/2020/06/19/the-right-display-for-now.html) describes choosing between streaming logs, a terminal dashboard, and a browser interface.
- **Lazydocker.** A [keyboard-driven container dashboard](https://github.com/jesseduffield/lazydocker) with live logs and resource statistics. Relevant to an optional monitoring mode.
- **Podman.** Its [`compose` command](https://docs.podman.io/en/latest/markdown/podman-compose.1.html) delegates to an external Compose provider. The provider determines the presentation.

## Ideas for Wick

- Share a structured operation model across Compose, image pulls, builds, and engine startup. Render it through terminal, plain, JSON, and quiet modes.
- Keep compact, in-place progress rows and adapt detail to available terminal space. Offer expanded layer or operation details.
- Show actual transferred bytes, measured throughput, and elapsed time. Display percentages only when totals are known. Distinguish downloading, extracting, and cached content.
- Explain dependency waits and health-check failures. Identify the service or operation blocking progress.
- Surface published endpoints when available. Use clickable URLs where supported and identify HTTP readiness only when established.
- Report reused resources and reasons for recreation. Collapse successful operations into a compact summary and retain useful failure diagnostics.
- Preserve native scrollback and transition naturally into live logs. Restore the progress region during shutdown.
- Consider optional interactive log filtering and dependency inspection after the basic presentation is established.

### Illustrative startup

```text
◆ wordpress-mysql                              4.2s

  Images
  ✓ mariadb:11.8         Cached
  ↓ wordpress:latest     ━━━━━━━━━━━╸────  68%  42 MB/s

  Services
  ◉ db                   Waiting for health check
  ○ wordpress            Waiting for db
```

### Existing project

```text
◆ wordpress-mysql                              2.4s

  ✓ db                   Already running
  ↻ wordpress            Recreated · configuration changed
  ✓ network              Reused
  ✓ db-data              Reused

  2 running · 1 recreated
  → http://localhost:18080
```

### Failure

```text
◆ wordpress-mysql                      Failed · 32s

  ✓ Images ready
  ✗ db                   Health check failed
    └─ mysqladmin: connection refused
  ○ wordpress            Blocked by db

  Inspect logs: wick compose logs db
```

The examples are illustrative design sketches. Compose's visual simplicity, nerdctl's quantitative pull information, and Dagger's operation model provide a direction for Wick's presentation work.
