# Native Compose in Wick

`wick/compose/` belongs to the native Wick client. Configuration runs locally
without a Docker plugin, engine socket, VM or image pull. Docker Compose is the
reference implementation for differential tests.

```sh
zig build wick-client
zig-out/bin/wick compose -f - config --format json <<'YAML'
name: demo
services:
  web:
    image: alpine
    command: ["echo", "hello"]
    depends_on: [cache]
  cache:
    image: redis
YAML
```

## Verified scope

Use one YAML or JSON document via `-f FILE`, `-f -` or a standard Compose
filename in the current directory. Project name precedence is `-p`, top-level
`name`, then the project directory. Wick emits JSON by default. It also
supports `--services`, `--images` and `--quiet`. A successful check means the
configuration fits this parser's subset. It says nothing about image availability
or runtime support.

Services require an image. Supported forms include list commands and entrypoints,
literal environment mappings or KEY=VALUE lists, short dependencies, the implicit
default network and `network_mode: none`. The parser treats non-null scalars as
text. Use quoted strings for values subject to YAML type conversion. The parser
rejects interpolation, aliases, explicit tags, multiple documents and unsupported
fields. It has no .env loading, parent directory search or automatic overrides.
Limits are 256 KiB, 8,192 parser events, 16 levels and 128 services.

## Keeping up with upstream

1. Run `zig build check` on each change. With dependencies cached this runs
   offline. The host Zig generator checks the SHA-256 of the local
   [Compose schema](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/schema/compose-spec.json)
   and emits project and service enums into Zig's build cache. It follows
   service allOf references. New fields default to unsupported. The generator
   covers field names only. Value validation, normalization and dependency
   checks stay explicit in model.zig. The client links the parser sources from
   [libyaml 0.2.5](https://github.com/yaml/libyaml/tree/0.2.5) pinned in build.zig.zon.
2. Run `zig build wick-compose-test` on each feature and Docker Compose
   upgrade. It prints the installed version, compares complete parsed JSON,
   compares service and image lines as multisets, checks quiet output and
   requires both CLIs to reject negative cases. Add fixtures for each supported
   syntax. The initial baseline was Docker Compose 5.8.1 with four projects
   and five invalid inputs. Keep checking the same release when changing Wick
   to distinguish regressions from reference changes.
3. Periodically run `zig build wick-compose-drift` with network access. It
   resolves upstream HEAD, prints the immutable schema URL and digest and
   fails on any byte change. Review the JSON diff and prose changes, including
   [service semantics](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/05-services.md).
   Replace compose-spec.json from that URL, review LICENSE, update the pin
   and revision references and rerun both suites. The check never writes
   source files. Schema comparison cannot detect behavior-only changes.

## Next acceptance tests

- Normalize the pair probe's loopback port, project bind and named volume.
  Compare relative path resolution, lists and long syntax with Docker.
  Authorize host paths independently before starting any service.
- Implement `wick compose up -d`, `ps` and `down` against Wick's private socket.
  Validate the entire project against engine capabilities before mutation.
  Track project and service ownership, reconcile repeated starts and unwind
  newly created resources after partial failure. Stop in reverse dependency order.
- Run the two-service project from [the roadmap](PLAN.md) on disposable
  stores. Verify DNS, HTTP, live edits, restart, volume survival, shutdown
  in flight and cleanup without touching unrelated projects. Record these
  hardware results separately from config tests.
