"""Compare complete config models without starting Docker Engine or a VM."""

import difflib
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

PROFILE_PROJECT = """name: demo
services:
  db: {image: redis, profiles: []}
  test: {image: alpine, profiles: [dev, ci, dev], depends_on: [db]}
  shell: {image: busybox, profiles: [dev]}
  debug: {image: alpine, profiles: [debug]}
"""

CASES = {
    "no-normalize": """name: demo
services:
  app:
    image: alpine
    command: echo hello
    pull_policy: if_not_present
    build: {args: [WICK_TEST_SHELL, WICK_TEST_ABSENT, FIXED=value]}
    env_file: service.env
    environment: [WICK_TEST_SHELL]
    volumes: [data:/data/, './foo:/foo', {type: volume, source: data, target: /long/}]
    secrets: [token]
  db:
    image: alpine
    pid: service:app
    networks: [custom]
  empty:
    image: alpine
    networks: []
volumes: {data: {}}
networks: {custom: {}}
secrets: {token: {environment: WICK_TEST_SHELL}}
""",
    "service-attach": """name: demo
services:
  normal: {image: alpine}
  silent: {image: alpine, attach: false}
  loud: {image: alpine, attach: "${WICK_TEST_ATTACH:-true}"}
  background: {image: alpine, attach: 'off'}
""",
    "service-terminals": """name: demo
services:
  plain: {image: alpine, tty: false}
  shell: {image: alpine, tty: true, stdin_open: true}
""",
    "image-pull-policies": """name: demo
services:
  fresh: {image: alpine, pull_policy: always}
  cached: {image: alpine, pull_policy: if_not_present}
  local: {image: alpine, pull_policy: never}
  missing: {image: alpine, pull_policy: missing}
""",
    "develop": """
name: sample
services:
  web:
    image: alpine
    develop:
      watch:
        - action: sync+exec
          path: ./src
          target: /srv
          initial_sync: true
          ignore: '*.go'
          include: ['a', 'b']
          exec:
            command: echo "two words"
            user: app
            working_dir: /foo
            environment: [A=one, UNSET_WICK_HOOK]
            privileged: false
        - {action: restart, path: .}
        - {action: sync, path: ./foo, target: /foo, initial_sync: false}

        - {action: sync+restart, path: config, target: /settings}
        - {action: rebuild, path: Dockerfile}
""",
    "yaml-scalars": r"""---
name: demo
x-user: &uid "1001"
x-env: &env
  MESSAGE: >-
    first
    second

    last
  SCRIPT: |
    echo "hello"
    # preserved
  SLASH: 'it''s a URL: https://example.com/#fragment'
  ESCAPES: "tab\tquote\"snow\u2603"
services:
  worker:
    image: alpine
    user: *uid
    environment:
      <<: *env
      QUOTED: 'null'
      EMPTY: ""
    command:
    - echo
    - "$$HOME"
...
""",
    "json-document": '{"name":"demo","services":{"web":{"image":"alpine","command":["echo","ok"]}}}',
    "pid-modes": """name: demo
services:
  db: {image: alpine, pid: private}
  api: {image: alpine, pid: "service:db"}
  tool: {image: alpine, pid: host}
  dependent: {image: alpine, pid: "service:db", depends_on: {db: {condition: service_healthy}}}
""",
    "profiles-pid": """name: demo
services:
  api: {image: alpine}
  side: {image: alpine, profiles: [optional], pid: host}
""",
    "restart-policies": """name: demo
services:
  api: {image: alpine, restart: unless-stopped}
  db: {image: alpine, restart: always}
  task: {image: alpine, restart: "on-failure:3"}
  retry: {image: alpine, restart: on-failure}
  once: {image: alpine, restart: "no"}
""",
    "service-users": """name: demo
services:
  app: {image: alpine, user: "app:staff"}
  db: {image: alpine, user: "1234"}
  web: {image: alpine, user: "1001:1010"}
""",
    "external-driver": "name: demo\nservices: {app: {image: alpine}}\nnetworks: {default: {driver: bridge, external: true}}",
    "custom-bridge": """name: demo
services:
  db: {image: alpine, networks: [storage]}
  web: {image: alpine, networks: {storage: {}}}
networks:
  storage:
    driver: bridge
  unused: {}
""",
    "bridge-memberships": """name: demo
services:
  gateway: {image: alpine, networks: [front, back]}
  api: {image: alpine, networks: {back: null}}
  sidecar: {image: alpine}
networks:
  default: {driver: bridge}
  front: {external: true}
  back: {name: shared-dev, driver: bridge}
""",
    "network-aliases": """name: demo
services:
  app:
    image: alpine
    networks:
      default:
        aliases: [web, api]
""",
    "named-network": """name: demo
networks:
  default: {name: "team-${WICK_TEST_SHELL}"}
services:
  api:
    image: alpine
    networks: [default]
    extra_hosts:
      - dev.local=127.0.0.1
      - ipv6:[::1]
      - host.docker.internal:host-gateway
  web:
    image: alpine
    networks: {default: {}}
    extra_hosts:
      peer: [192.0.2.3, 192.0.2.1]
      loopback: "::1"
  isolated:
    image: alpine
    network_mode: none
    extra_hosts: [sample=127.0.0.1]
""",
    "labels": """name: demo
services:
  api:
    image: alpine
    label_file: [one.labels, two.labels]
    labels: [env=inline, flag, eq=a=b, foo.bar=$WICK_TEST_SHELL]
  job:
    image: alpine
    label_file: one.labels
    labels:
      env: changed
      empty:
      com.datadoghq.ad.logs: '[{"source":"test"}]'
  off: {profiles: [debug], image: alpine, label_file: ignored.labels}
""",
    "service-fragments": """name: fragments
x-common: &common
  image: &image alpine
  command: &cmd [echo, "$$LITERAL", "$WICK_TEST_SHELL"]
  environment: &env {MODE: shared, KEEP: "$WICK_TEST_SHELL"}
x-secondary: &secondary
  image: redis
  working_dir: /app
services:
  api:
    <<: [*common, *secondary]
    environment: {<<: *env, MODE: local}
  worker:
    command: [sleep, "300"]
    <<: *common
    x-local: ignored
  job:
    image: *image
    command: *cmd
    environment: *env
""",
    "service-alias": """name: aliases
services:
  first: &app
    image: alpine
    environment: [KEY=$$VALUE]
    healthcheck: {test: [CMD, "true"]}
  second: *app
""",
    "profiles-disabled": "name: demo\nservices: {tool: {image: alpine, profiles: [dev]}}",
    "profiles-default": PROFILE_PROJECT,
    "profiles-all": PROFILE_PROJECT,
    "profiles-repeat": PROFILE_PROJECT,
    "profiles-env": PROFILE_PROJECT,
    "profiles-override": PROFILE_PROJECT,
    "anonymous-mounts": """name: demo
services:
  web:
    image: alpine
    volumes:
      - ./src:/app
      - /app/node_modules
      - type: volume
        target: /cache
        read_only: true
        volume: {nocopy: true}
""",
    "nested-mounts": """name: demo
services:
  web:
    image: alpine
    volumes:
      - type: volume
        source: deps
        target: /app/node_modules
        volume: {nocopy: true}
      - type: bind
        source: ./src
        target: /app
        read_only: true
        bind: {create_host_path: false}
      - {type: bind, source: ./src/app.ini, target: /etc/app.ini, read_only: true}
      - {type: volume, source: cache, target: /cache}
      - cache:/mirror:ro
volumes: {deps: {}, cache: {}}
""",
    "private-ports": """name: demo
services:
  db: {image: mariadb, expose: [3306, 33060, "53/udp", "8000-8002/tcp", 3306]}
  web: {image: wordpress, expose: []}
""",
    "multiple-ports": """name: demo
services:
  web:
    image: busybox
    ports: ["18000:8080", "127.0.0.1:18001:8081/tcp", "18002:8080"]
  api:
    image: busybox
    container_name: custom-api
    hostname: api.example
    tmpfs: /tmp
    read_only: true
    ports: ["18003:8080", "18003:8080/udp"]
""",
    "replicas": """name: demo
services:
  api:
    image: alpine
    scale: 3
  worker: {image: alpine, scale: 2}
  idle: {image: alpine, scale: 0}
""",
    "health": """name: demo
services:
  db:
    image: alpine
    healthcheck:
      test: "test -f /tmp/ready"
      retries: 2
      interval: 60s
      timeout: 1500ms
      start_period: 10s
      start_interval: 100ms
  api:
    image: alpine
    healthcheck: {test: [CMD, "true"]}
    depends_on: {db: {condition: service_healthy}}
  web: {image: alpine, healthcheck: {disable: true}}
""",
    "lifecycle": """name: demo
services:
  job: {image: alpine, stop_grace_period: 2000ms}
  app:
    image: alpine
    stop_grace_period: 10s
    stop_signal: SIGINT
    depends_on: {job: {condition: service_completed_successfully}}
""",
    "variables": r"""name: demo
services:
  app:
    image: "${WICK_TEST_IMAGE:-alpine}:${WICK_TEST_TAG:-${WICK_TEST_FALLBACK:-latest}}"
    command: [echo, "$$HOSTNAME", "$WICK_TEST_SHELL", "${WICK_TEST_QUOTED}"]
    env_file:
      - service.env
      - {path: missing, required: false}
      - {path: override.env, required: true}
      - {path: raw.env, format: raw}
    environment:
      WICK_TEST_PASS:
      WICK_TEST_MISSING:
      EXPLICIT: "from yaml"
      PROJECT: "$COMPOSE_PROJECT_NAME"
      EMPTY: ""
      REQUIRED: "${WICK_TEST_PASS:?must exist}"
      ALTERNATE: "${WICK_TEST_EMPTY+set}/${WICK_TEST_EMPTY:+nonempty}"
      DEFAULTS: "${WICK_TEST_EMPTY-s}/${WICK_TEST_EMPTY:-n}"
      ESCAPE: "$$LITERAL"
  sibling:
    image: alpine
    environment: [WICK_TEST_SHELL, WICK_TEST_PASS, WICK_TEST_MISSING, EMPTY=, TEST=$WICK_TEST_QUOTED]
    build:
      context: "./${WICK_TEST_PASS}"
      args: [WICK_TEST_PASS, WICK_TEST_MISSING, TAG=$WICK_TEST_TAG]
""",
    "explicit-files": """name: demo
services:
  app:
    image: alpine
    env_file: service.env
    environment: [WICK_TEST_PASS, WICK_TEST_QUOTED, WICK_TEST_TAG, WICK_TEST_SHELL, CHECK=$WICK_TEST_REF]
""",
    "scalar-commands": r"""name: demo
services:
  api:
    image: alpine
    entrypoint: /bin/sh -c
    command: >-
      'echo "$$HOSTNAME" && sleep 30'
    depends_on:
      db:
        condition: service_started
        required: true
        restart: false
  db:
    image: alpine
    command: >-
      echo before" and "after '' a\ b
  worker:
    image: alpine
    entrypoint: ""
    command: [sh, -c, "echo $$HOME"]
  empty:
    image: alpine
    command: ""
""",
    "runtime-secrets": """name: demo
services:
  api:
    image: alpine
    secrets:
      - config
      - source: credential
        target: token
        mode: 0400
        uid: "65534"
        gid: "65534"
  worker: {image: alpine}
secrets:
  config: {file: ../private/config}
  credential: {environment: WICK_TEST_SECRET}
  unused: {file: missing}
""",
    "build-attestations": """name: demo
services:
  app:
    build: {context: ., sbom: true, provenance: mode=max}
  worker:
    build: {context: ., sbom: false, provenance: false}
  empty:
    build: {context: ., sbom: "", provenance: ""}
""",
    "build-ssh": """name: demo
services:
  api:
    build:
      context: ./api
      ssh: [z=/tmp/last, default, named=./agent.sock, z=/tmp/new]
  worker:
    build:
      ssh: {default: null, deploy: ../agent.sock}
  empty:
    build:
      ssh: []
""",
    "build-secrets": """name: demo
services:
  api:
    build:
      dockerfile_inline: |
        FROM alpine
        RUN --mount=type=secret,id=access,env=KEY test -n "$$KEY"
      secrets:
        - config
        - source: credential
          target: access
          mode: 0400
          uid: "1000"
          gid: "1001"
  worker: {build: .}
secrets:
  config: {file: ../private/credential.txt}
  credential: {environment: WICK_TEST_SECRET, name: custom}
  unused: {environment: NOT_SET}
""",
    "build": """name: trial
services:
  api:
    build:
      context: ./api
      dockerfile: dev.Dockerfile
      target: release
      args: [MODE=dev, QUERY=a=b]
      labels: {example.test: yesplease}
      tags: [demo/api:other]
      additional_contexts: [base=service:base, assets=./assets]
      platforms: [linux/arm64]
      pull: true
      no_cache: true
      network: none
    platform: linux/arm64
    image: demo/api:dev
    pull_policy: build
    depends_on: [base]
  base: {build: ./base}
  inline:
    build:
      dockerfile_inline: |
        FROM scratch
        COPY data /data
      no_cache: false
""",
    "service-limits": """name: limits
services:
  app:
    image: alpine
    volumes: ["~/minecraft_data:/data"]
    scale: 2
    mem_limit: 1.5G
    cpus: "0.5"
    pids_limit: 64
    cgroup_parent: /ci/build
  worker:
    image: alpine
    mem_limit: 256MiB
    cpus: "0.25"
    pids_limit: 32
    cgroup_parent: ci/build
  default:
    image: alpine
    cgroup_parent: ""
""",
    "resources": """name: trial
services:
  web:
    image: alpine
    working_dir: /src
    ports: ["127.0.0.1:18000:8080"]
    volumes: ["./src:/src:ro"]
  db:
    image: alpine
    volumes: ["data:/data"]
volumes:
  data:
""",
    "pair": """name: Demo_Project
services:
  web:
    image: alpine:3
    command: ["echo", "hi"]
    environment: ["MODE=test", "QUERY=a=b"]
    depends_on: [db]
  db:
    image: redis
    environment: {REGION: west}
""",
    "isolated": """services:
  worker:
    image: alpine
    network_mode: none
    entrypoint: ["/bin/sh", "-c"]
    command: ["echo ok"]
""",
    "json": '{"services":{"example":{"image":"alpine","command":[]}}}',
    "override": "name: fromfile\nservices: {one: {image: alpine}, two: {image: alpine}}",
}

INVALID = {
    "build-ssh-scalar": "services: {app: {build: {ssh: default}}}",
    "build-ssh-bare-id": "services: {app: {build: {ssh: [named]}}}",
    "attach-invalid": "services: {app: {image: alpine, attach: invalid}}",
    "attach-numeric": "services: {app: {image: alpine, attach: 1}}",
    "read-only": "services: {app: {image: alpine, read_only: invalid}}",
    "watch-action": "services: {app: {image: alpine, develop: {watch: [{path: ., action: run}]}}}",
    "watch-target": "services: {app: {image: alpine, develop: {watch: [{path: ., action: sync}]}}}",
    "watch-path": "services: {app: {image: alpine, develop: {watch: [{action: restart}]}}}",
    "watch-extra": "services: {app: {image: alpine, develop: {watch: [{action: restart, path: ., typo: bad}]}}}",
    "watch-hook": "services: {app: {image: alpine, develop: {watch: [{path: ., action: sync+exec, target: /app, exec: {user: app}}]}}}",
    "numeric-user": "name: demo\nservices: {app: {image: alpine, user: 1234}}",
    "both-networks": "name: demo\nservices: {app: {image: alpine, networks: [default], network_mode: none}}",
    "undeclared-default-peer": "name: demo\nservices: {app: {image: alpine, networks: [existing, missing]}}\nnetworks: {existing: {}}",
    "unknown-network": "name: demo\nservices: {app: {image: alpine, networks: [missing]}}",
    "missing-labels": "name: demo\nservices: {api: {image: alpine, label_file: missing.labels}}",
    "invalid-labels": "name: demo\nservices: {api: {image: alpine, labels: {key: [nested]}}}",
    "alias-undefined": "services: {app: *unknown}",
    "alias-recursive": "services: {app: &app {<<: *app, image: alpine}}",
    "alias-nonmapping": "services: {app: {<<: [one, two], image: alpine}}",
    "profile-type": "name: demo\nservices: {app: {image: alpine, profiles: dev}}",
    "profile-dependency": "name: demo\nservices: {app: {image: alpine, depends_on: [db]}, db: {image: alpine, profiles: [dev]}}",
    "required-variable": 'services: {api: {image: "${WICK_TEST_MISSING:?required}"}}',
    "bad-interpolation": 'services: {api: {image: "${WICK_TEST_MISSING"}}',
    "missing-env": "services: {api: {image: alpine, env_file: absent.env}}",
    "malformed-env": "services: {api: {image: alpine, env_file: bad.env}}",
    "unclosed-quote": """services: {api: {image: alpine, command: "echo 'oops"}}""",
    "missing-condition": ("services: {api: {image: alpine, depends_on: {db: {}}}, "
                          "db: {image: alpine}}"),
    "invalid-sbom": "services: {app: {build: {sbom: 123}}}",
    "invalid-provenance": "services: {app: {build: {provenance: [true]}}}",
    "undefined-secret": "services: {api: {build: {secrets: [missing]}}}",
    "secret-source": "services: {api: {build: {secrets: [a]}}}\nsecrets: {a: {}}",
    "secret-both": ("services: {api: {build: {secrets: [a]}}}\n"
                    "secrets: {a: {file: token, environment: TOKEN}}"),
    "both-files": "services: {a: {build: {dockerfile: test, dockerfile_inline: test}}}",
    "missing-image-build": "services: {worker: {command: [echo]}}",
    "unknown-build": "services: {api: {build: {typo: foo}}}",
    "undefined-volume": "services: {web: {image: alpine, volumes: ['missing:/data']}}",
    "cycle": "services: {a: {image: x, depends_on: [b]}, b: {image: x, depends_on: [a]}}",
    "missing": "services: {web: {image: alpine, depends_on: [db]}}",
    "typo": "services: {web: {imgae: alpine}}",
    "duplicate": "services: {web: {image: alpine, image: redis}}",
    "malformed": "services: [",
}


def invoke(cli, args, cwd, invalid=False):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("COMPOSE_", "WICK_TEST_"))}
    env["WICK_TEST_SHELL"] = "shell"
    result = subprocess.run(
        [*cli, *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=15
    )
    if invalid:
        if result.returncode <= 0 or result.stdout:
            raise AssertionError((cli, args, result))
    elif result.returncode:
        raise AssertionError((cli, args, result.stderr))
    return result.stdout


def compare_layers(docker, wick, directory):
    cwd = directory / "layers"
    cwd.mkdir()
    other = cwd / "local"
    other.mkdir()
    base = cwd / "compose.yaml"
    local = cwd / "compose.override.yaml"
    (cwd / "first.env").write_text("FROM_FILE=first\nBEFORE=first\n")
    (cwd / "last.env").write_text("FROM_FILE=last\n")
    base.write_text("""name: original
services:
  app:
    image: alpine
    command: [echo, original]
    attach: true
    tmpfs: /tmp
    read_only: true
    entrypoint: [sh, -c]
    environment: [A=base, KEEP=$WICK_TEST_SHELL, PROJECT=$COMPOSE_PROJECT_NAME]
    env_file: first.env
    ports: ["18000:8080"]
    expose: [80, 81]
    volumes: ["./old:/work:ro", "data:/data"]
    depends_on: [db]
    healthcheck:
      test: [CMD, "true"]
      interval: 5s
  db: {image: redis}
volumes: {data: {}}
""")
    override = """name: local
services:
  app:
    command: [echo, "$$USER", "$WICK_TEST_SHELL"]
    attach: false
    entrypoint: []
    environment: {A: local, B: added}
    tmpfs: [/tmp]
    read_only: false
    env_file: [last.env]
    volumes: [{type: bind, source: ./new, target: /work, read_only: true}]
    ports: ["18000:8080/tcp", "18001:8081"]
    expose: ["80/tcp", 81, 82]
    depends_on: {cache: {condition: service_started}}
    healthcheck:
      test: [CMD, echo, ready]
      timeout: 1s
  cache: {image: redis}
"""
    local.write_text(override)
    (other / "dev.yml").write_text(override)
    (other / "last.yaml").write_text("""services:
  app:
    command: null
    environment: [A=third, B=final]
    ports: !reset []
    volumes: !override ["./selected:/work"]
    depends_on: !override [db]
    healthcheck: !reset null
""")

    def check(*files, invalid=False):
        args = [*files, "config", "--format", "json"]
        outputs = [invoke(cli, args, cwd, invalid) for cli in (docker, wick)]
        if invalid:
            return
        left, right = [json.dumps(json.loads(s), sort_keys=True, indent=2) for s in outputs]
        if left != right:
            diff = difflib.unified_diff(left.splitlines(), right.splitlines(), "docker", "wick")
            raise AssertionError(f"{args}\n" + "\n".join(diff))

    check()
    check("-f", "compose.yaml")
    check("-f", "compose.yaml", "--file=local/dev.yml")
    check("-p", "chosen", "-f", "compose.yaml", "--file", "local/dev.yml",
          "-f", "local/last.yaml")
    (other / "empty.yml").write_text("""services:
  app:
    volumes: !override []
    ports: !override []
    command: !override []
    depends_on: !override {}
""")
    check("-f", base.name, "-f", "local/empty.yml")
    (cwd / "base.labels").write_text("base=yes\norder=first\n")
    (cwd / "dev.labels").write_text("order=last\n")
    (other / "labels.yaml").write_text("""services:
  app: {label_file: base.labels, labels: [change=old, keep]}
""")
    (other / "more.yaml").write_text("""services:
  app: {label_file: [dev.labels], labels: {change: new}}
""")
    check("-f", base.name, "-f", "local/labels.yaml", "-f", "local/more.yaml")
    (other / "hosts.yml").write_text("""services:
  app: {networks: [default], extra_hosts: [dev=127.0.0.1, other=192.0.2.5]}
networks: {default: {name: first}}
""")
    (other / "merged.yml").write_text("""services:
  app: {networks: [default], extra_hosts: {dev: "192.0.2.10"}}
networks: {default: {name: second}}
""")
    check("-f", base.name, "-f", "local/hosts.yml", "-f", "local/merged.yml")
    local.rename(cwd / "docker-compose.override.yml")
    check()
    base.write_text("""name: build
services:
  app:
    build: ./src
    secrets: [token]
    environment: {DELETE: old, KEEP: same}
secrets: {token: {file: ./old}}
""")
    extra = cwd / "docker-compose.override.yml"
    extra.write_text("""services:
  app:
    build: {args: [A=one, KEEP=yes]}
    secrets: [{source: updated, target: /run/secrets/token}]
    environment: {DELETE: !reset null}
secrets: {updated: {file: ./new}}
""")
    check()
    (other / "build.yaml").write_text("""services:
  app:
    build:
      args: {A: two}
      dockerfile: Devfile
""")
    check("-f", base.name, "-f", extra.name, "-f", "local/build.yaml")
    base.write_text('services: {app: {image: "${WICK_TEST_ABSENT:?missing}"}}\n')
    extra.write_text("services: {app: {image: alpine}}\n")
    check(invalid=True)
    base.write_text("services: {app: {image: alpine}}\n")
    extra.write_text("services: [\n")
    check(invalid=True)
    print("Matched Compose file discovery, ordered merges, path resolution and override errors")


def compare_extends(docker, wick, directory):
    cwd = directory / "inheritance"
    library = cwd / "library"
    nested = library / "nested"
    nested.mkdir(parents=True)
    base = cwd / "compose.yaml"

    def check(*args, invalid=False, config_flags=()):
        flags = [*args, "config", "--format", "json", *config_flags]
        outputs = [invoke(cli, flags, cwd, invalid) for cli in (docker, wick)]
        if not invalid:
            a, b = [json.dumps(json.loads(s), sort_keys=True, indent=2) for s in outputs]
            if a != b:
                raise AssertionError("\n".join(difflib.unified_diff(
                    a.splitlines(), b.splitlines(), "docker", "wick")))

    base.write_text("""services:
  left:
    extends: middle
    environment: {A: child}
    command: [echo, new]
    volumes: ["./child:/app:ro"]
  right: {extends: {service: middle}}
  cleared:
    extends: shared
    command: !reset []
    labels: !override {only: mine}
  middle:
    extends: shared
    environment: [B=middle]
    labels: [source=middle]
  shared:
    image: alpine
    command: [echo, old]
    environment: [A=base, KEEP=$$literal, HOST=$WICK_TEST_SHELL]
    labels: {source: original, other: hello}
    volumes: ["./shared:/app"]
""")
    check()
    (cwd / "override.yml").write_text("services: {shared: {environment: {A: override}}}")
    check("-f", "compose.yaml", "-f", "override.yml")
    (nested / "base.env").write_text("SOURCE=nested\n")
    (library / "tags").write_text("tier=template\n")
    (nested / "base.yaml").write_text("""services:
  source:
    image: alpine
    build: {context: ./context, args: [A=base], additional_contexts: [lib=./lib], ssh: [default, named=./agent]}
    env_file: [{path: base.env}]
    volumes: ["./src:/src:ro", "data:/data"]
    depends_on: [db]
    healthcheck: {test: [CMD, echo], interval: 2s}
  unused: {image: ignored}
""")
    (library / "services.yml").write_text("""services:
  common:
    extends: {file: nested/base.yaml, service: source}
    label_file: tags
    volumes: [{type: bind, source: ./config, target: /etc/app, read_only: true}]
    environment: {MODE: "$WICK_TEST_SHELL"}
  derived: {extends: common, restart: always, environment: !override {MODE: derived}}
""")
    base.write_text("""services:
  app:
    extends: {file: "library/${WICK_TEST_FILE:-services.yml}", service: derived}
    build: {args: {A: own}, ssh: {named: ./override, another: ./socket}}
    healthcheck: {test: [CMD, "true"]}
    volumes: ["./local:/src"]
  worker: {extends: {file: library/services.yml, service: common}}
  db: {image: alpine}
volumes: {data: {}}
""")
    check()
    check(config_flags=["--no-path-resolution"])
    for value in ("absent", "{service: app}", "{file: absent.yml, service: app}",
                  "{file: library/services.yml}", "{service: app, invalid: value}"):
        base.write_text("services: {app: {extends: " + value + "}}")
        check(invalid=True)
    (library / "cycle.yml").write_text(
        "services: {again: {extends: {file: ../compose.yaml, service: app}}}")
    base.write_text("services: {app: {extends: {file: library/cycle.yml, service: again}}}")
    check(invalid=True)
    print("Matched local and cross-file inheritance, overrides, path resolution and cycles")


def compare_include(docker, wick, directory):
    cwd = directory / "includes"
    lib = cwd / "lib"
    nested = lib / "nested"
    nested.mkdir(parents=True)
    base = cwd / "compose.yaml"

    def check(*flags, invalid=False):
        args = ["config", "--format", "json", *flags]
        outputs = [invoke(cli, args, cwd, invalid) for cli in (docker, wick)]
        if invalid:
            return
        a, b = [json.dumps(json.loads(s), sort_keys=True, indent=2) for s in outputs]
        if a != b:
            raise AssertionError("\n".join(difflib.unified_diff(
                a.splitlines(), b.splitlines(), "docker", "wick")))

    (cwd / ".env").write_text("WICK_TEST_ROOT=root\n")
    (lib / ".env").write_text("WICK_TEST_ROOT=ignored\nWICK_TEST_LOCAL=library\n")
    (lib / "runtime.env").write_text("RUNTIME=file\n")
    (lib / "tags").write_text("tier=db\n")
    (nested / ".env").write_text("WICK_TEST_NESTED=inner\n")
    (nested / "cache.yml").write_text("""services:
  cache:
    image: alpine
    environment: [WICK_TEST_NESTED, LOCAL=$WICK_TEST_LOCAL]
    volumes: ["./src:/src:ro"]
""")
    (lib / "base.yml").write_text("services: {common: {image: alpine, label_file: tags}}")
    (lib / "db.yml").write_text("""name: ignored
include: [nested/cache.yml]
services:
  db:
    extends: {file: base.yml, service: common}
    environment: [WICK_TEST_LOCAL, ROOT=$WICK_TEST_ROOT, PROJECT=$COMPOSE_PROJECT_NAME]
    env_file: runtime.env
    secrets: [key]
    build: {args: [A=one], ssh: [default, agent=./socket]}
    volumes: [data:/data, "./src:/app"]
    depends_on: [cache]
volumes: {data: {}}
secrets: {key: {file: key.txt}}
""")
    base.write_text("""name: demo
include: [lib/db.yml]
services:
  api: {image: alpine, environment: [WICK_TEST_LOCAL], depends_on: [db]}
""")
    check()
    check("--no-env-resolution")
    check("--no-path-resolution")
    check("--no-path-resolution", "--no-env-resolution")
    (cwd / "first.env").write_text("WICK_TEST_LOCAL=first\n")
    (cwd / "last.env").write_text("WICK_TEST_LOCAL=last\n")
    (cwd / "override.yml").write_text("""services:
  db:
    environment: [LAYER=$WICK_TEST_LOCAL]
    volumes: ["./changed:/app"]
""")
    base.write_text("""name: demo
include:
  - path: [lib/db.yml, override.yml]
    project_directory: lib
    env_file: [first.env, last.env]
services:
  db: {environment: {ROOT: parent}}
""")
    check()
    (cwd / "other.yml").write_text("services: {db: {image: busybox, labels: {extra: ok}}}")
    base.write_text("include: [lib/db.yml, other.yml]")
    check()
    (lib / "cycle.yml").write_text("include: [../compose.yaml]")
    for entry in ("lib/cycle.yml", "missing.yml", "{path: lib/db.yml, env_file: absent.env}",
                  "{path: [lib/db.yml, missing.yml]}"):
        base.write_text("include: [" + entry + "]")
        check(invalid=True)
    print("Matched nested includes, environment scope, path groups, resources and failures")


def compare_output(docker, wick, directory):
    cwd = directory / "output"
    cwd.mkdir()
    project = cwd / "compose.yaml"
    project.write_text("name: demo\nservices: {app: {image: alpine}}\n")
    destination = cwd / "rendered.json"
    original = "existing content" * 100
    expected = json.loads(invoke(docker, ["config", "--format", "json"], cwd))
    for cli in (docker, wick):
        stdout = invoke(cli, ["config", "--format", "json"], cwd)
        for dry in (["config", "--dry-run"], ["config", "--dry-run=true"],
                    ["config", "--dry-run=false"], ["--dry-run", "config"]):
            assert invoke(cli, [*dry, "--format", "json"], cwd) == stdout
            for selector in ("--services", "--images", "--profiles", "--networks", "--volumes", "-q"):
                assert invoke(cli, [*dry, selector], cwd) == invoke(cli, ["config", selector], cwd)
            assert invoke(cli, [*dry, "--format", "json", "-o", destination.name], cwd) == ""
            assert json.loads(destination.read_text()) == expected
        invoke(cli, ["config", "--dry-run=invalid"], cwd, invalid=True)
        invoke(cli, ["config", "--no-normalize=invalid"], cwd, invalid=True)
        raw = ["config", "--no-normalize", "--format", "json"]
        unnormalized = json.loads(invoke(cli, raw, cwd))
        assert "networks" not in unnormalized
        assert invoke(cli, [*raw, "-o", destination.name], cwd) == ""
        assert json.loads(destination.read_text()) == unnormalized
        default_raw = invoke(cli, ["config", "--no-normalize"], cwd)
        assert invoke(cli, ["config", "--no-normalize", "-o", destination.name], cwd) == ""
        assert destination.read_text() == default_raw
        for flags in (["--output", destination.name], ["-o", str(destination)],
                      [f"--output={destination.name}"], [f"-o{destination.name}"]):
            destination.write_text(original)
            assert invoke(cli, ["config", *flags, "--format", "json"], cwd) == ""
            assert destination.read_text() == stdout
            assert json.loads(destination.read_text()) == expected
        destination.unlink()
        assert invoke(cli, ["config", "--format", "json", "-o", destination.name], cwd) == ""
        assert json.loads(destination.read_text()) == expected
        default = invoke(cli, ["config"], cwd)
        assert invoke(cli, ["config", "-o", destination.name], cwd) == ""
        assert destination.read_text() == default
        destination.write_text(original)
        assert invoke(cli, ["config", "--output=", "--format", "json"], cwd) == stdout
        for selector in ("--services", "--images", "--profiles", "--networks", "--volumes", "-q"):
            assert invoke(cli, ["config", selector, "-o", destination.name], cwd) == invoke(
                cli, ["config", selector], cwd)
            assert destination.read_text() == original
        assert invoke(cli, ["config", "--format", "json", "-o", destination.name,
                            "-o", "last.json"], cwd) == ""
        assert destination.read_text() == original
        assert json.loads((cwd / "last.json").read_text()) == expected
        invoke(cli, ["config", "--format", "json", "-o", "missing/out.json"], cwd, invalid=True)
        invoke(cli, ["config", "--format", "json", "-o", "."], cwd, invalid=True)
        invoke(cli, ["config", "--output"], cwd, invalid=True)
        assert invoke(cli, ["config", "--format", "json", "-o", "-"], cwd) == ""
        assert json.loads((cwd / "-").read_text()) == expected
    project.write_text("services: [")
    for cli in (docker, wick):
        for flags in ([], ["--dry-run"]):
            invoke(cli, ["config", *flags, "--format", "json", "-o", destination.name], cwd, invalid=True)
            assert destination.read_text() == original
        absent = cwd / "absent.json"
        invoke(cli, ["config", "--format", "json", "-o", absent.name], cwd, invalid=True)
        assert not absent.exists()
    print("Matched config output paths, dry-run, overwrite, selectors and errors")

def compare_no_interpolate(docker, wick, directory, evidence):
    cwd = directory / "no-interpolate"
    cwd.mkdir()
    project = cwd / "compose.yaml"
    project.write_text("""name: ${WICK_TEST_NAME:-demo}
services:
  app:
    image: "alpine:${WICK_TEST_TAG:-latest}"
    command: ["$WICK_TEST_SHELL", "$$WICK_TEST_SHELL", "${WICK_TEST_REQUIRED:?required}", "${BROKEN"]
    environment: {A: "$WICK_TEST_SHELL", WICK_TEST_SHELL: null}
    env_file: absent.env
    ports: ["${WICK_TEST_PORT:-8080}:80", "8081:81"]
    volumes: ["./src:/src", "${WICK_TEST_SOURCE:-data}:/data"]
    build: {context: ./src, args: ["A=$WICK_TEST_SHELL"], additional_contexts: ["base=./base"], ssh: [default, "named=./agent", "home=~/agent"]}
    read_only: "${WICK_TEST_READ_ONLY:-true}"
    scale: 2
  dev: {image: busybox, profiles: [dev]}
volumes: {unused: {}}
""")
    flags = ["config", "--no-interpolate", "--format", "json"]
    expected = json.loads(invoke(docker, flags, cwd))
    assert expected["name"] == "wick_test_name-demo"
    app = expected["services"]["app"]
    assert app["command"] == ["$WICK_TEST_SHELL", "$$WICK_TEST_SHELL",
                              "${WICK_TEST_REQUIRED:?required}", "${BROKEN"]
    assert app["env_file"][0]["required"] is True
    assert app["environment"]["WICK_TEST_SHELL"] is None
    assert app["read_only"] == "${WICK_TEST_READ_ONLY:-true}"
    assert app["build"]["ssh"]["default"] is None
    assert app["ports"][0] == "${WICK_TEST_PORT:-8080}:80"
    assert set(expected["services"]) == {"app", "dev"}
    for extra in ([], ["--no-interpolate=true"], ["--no-env-resolution"],
                  ["--no-env-resolution=false"], ["app"], ["--dry-run"]):
        for cli in (docker, wick):
            actual = json.loads(invoke(cli, [*flags, *extra], cwd))
            assert actual == expected, (cli, extra, expected, actual)
    no_paths = [*flags, "--no-path-resolution"]
    expected_ssh = json.loads(invoke(docker, no_paths, cwd))["services"]["app"]["build"]["ssh"]
    actual_ssh = json.loads(invoke(wick, no_paths, cwd))["services"]["app"]["build"]["ssh"]
    assert actual_ssh == expected_ssh == {"default": None, "named": "./agent", "home": "~/agent"}
    for cli in (docker, wick):
        assert sorted(invoke(cli, ["config", "--no-interpolate", "--services"], cwd).splitlines()) == ["app", "dev"]
        assert invoke(cli, ["config", "-q", "--no-interpolate"], cwd) == ""
        invoke(cli, [*flags, "--no-interpolate=false"], cwd, invalid=True)
        invoke(cli, [*flags, "--no-interpolate=invalid"], cwd, invalid=True)
        invoke(cli, ["config", "--no-interpolate", "--images"], cwd, invalid=True)
        assert invoke(cli, [*flags, "-o", "result.json"], cwd) == ""
        assert json.loads((cwd / "result.json").read_text()) == expected
        # The default output is valid Compose YAML (Wick writes JSON).
        (cwd / "roundtrip.yaml").write_text(invoke(cli, ["config", "--no-interpolate"], cwd))
        assert json.loads(invoke(docker, ["-f", "roundtrip.yaml", *flags], cwd)) == expected
    for name in ("default", "yaml"):
        args = ["config", "--no-interpolate"]
        if name == "yaml":
            args += ["--format", "yaml"]
        assert json.loads(invoke(wick, args, cwd)) == expected

    # Selectors that decode a typed model retain their normal env-file and
    # profile behavior. Explicit false restores ordinary interpolation.
    project.write_text("""name: demo
services:
  app:
    image: "alpine:${WICK_TEST_TAG:-latest}"
    command: ["$WICK_TEST_SHELL", "$$WICK_TEST_SHELL"]
    environment: {A: "$WICK_TEST_SHELL", WICK_TEST_SHELL: null}
    env_file: service.env
    volumes: ["db:/data"]
  dev: {image: busybox, profiles: [dev]}
volumes: {db: {}}
""")
    (cwd / "service.env").write_text("FROM_FILE=$WICK_TEST_SHELL\n")
    for selector in (["--images"], ["--images", "dev"], ["--profiles"], ["--networks"], ["--volumes"],
                     ["--hash", "app"], ["--hash", "app", "--no-env-resolution"]):
        args = ["config", "--no-interpolate", *selector]
        assert sorted(invoke(docker, args, cwd).splitlines()) == sorted(invoke(wick, args, cwd).splitlines()), selector
    for cli in (docker, wick):
        ordinary = json.loads(invoke(cli, ["config", "--format", "json"], cwd))
        for extra in (["--no-interpolate=false"], ["--no-interpolate", "--no-interpolate=false"]):
            assert json.loads(invoke(cli, ["config", "--format", "json", *extra], cwd)) == ordinary
        assert json.loads(invoke(cli, ["config", "--format", "json", "--no-env-resolution",
                                       "--no-env-resolution=false"], cwd)) == ordinary
        invoke(cli, ["config", "--no-interpolate", "--lock-image-digests"], cwd, invalid=True)

    # Files referenced by include and extends use the same interpolation mode.
    library = cwd / "lib"
    library.mkdir()
    (library / "base.yaml").write_text('services: {base: {image: "alpine:$WICK_TEST_TAG", command: ["$$RAW"]}}')
    (library / "included.yaml").write_text('services: {included: {image: "busybox:${WICK_TEST_REQUIRED:?required}"}}')
    project.write_text("""name: demo
include: [lib/included.yaml]
services:
  app:
    extends: {file: lib/base.yaml, service: base}
    environment: {A: "$WICK_TEST_SHELL"}
""")
    (cwd / "compose.override.yaml").write_text('services: {app: {environment: {B: "$$RAW"}}}')
    expected = json.loads(invoke(docker, flags, cwd))
    actual = json.loads(invoke(wick, flags, cwd))
    assert actual == expected, (expected, actual)
    assert expected["services"]["app"]["command"] == ["$$RAW"]
    (cwd / "compose.override.yaml").unlink()
    for invalid in ("imgae: alpine", "image: []", "image: alpine, environment: invalid",
                    "image: alpine, read_only: 123", "image: alpine, networks: null"):
        project.write_text("services: {app: {" + invalid + "}}")
        for cli in (docker, wick):
            invoke(cli, flags, cwd, invalid=True)
    evidence["rejected"].extend(["config-no-interpolate-boolean", "config-no-interpolate-unknown-field",
                                 "config-no-interpolate-invalid-shape"])
    print("Matched config no-interpolate rendering, selectors, layered files and errors")


def compare_environment(docker, wick, directory):
    cwd = directory / "environment"
    cwd.mkdir()
    project = cwd / "compose.yaml"
    project.write_text("name: demo\nservices: {app: {image: alpine, env_file: service.env}}\n")
    (cwd / "service.env").write_text("SERVICE_ONLY=private\n")
    (cwd / ".env").write_text("Z=project\nEMPTY=\nVALUE='x=y $Z'\nUNUSED=yes\n")
    (cwd / "first.env").write_text("Z=first\nORDER=first\n")
    (cwd / "second.env").write_text("ORDER=second\nREF=$Z\n")
    # Use only synthetic values so a failing assertion cannot disclose credentials.
    env = {"PATH": os.environ["PATH"], "HOME": str(cwd), "PWD": str(cwd),
           "DOCKER_HOST": "unix:///nonexistent", "Z": "host", "MULTI": "first\nsecond"}

    if docker == ["docker", "compose"]:
        env["DOCKER_CONFIG"] = os.environ.get("DOCKER_CONFIG", str(Path.home() / ".docker"))
        env["DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND"] = "docker"

    def check(args, flags, extra=None, invalid=False):
        results = [subprocess.run([*cli, *args, "config", *flags], cwd=cwd,
                                  env=env | (extra or {}), capture_output=True,
                                  text=True, timeout=15) for cli in (docker, wick)]
        if invalid:
            assert all(r.returncode > 0 and not r.stdout for r in results), results
        else:
            assert all(r.returncode == 0 for r in results), results
            if "--environment=false" in flags:
                assert json.loads(results[0].stdout) == json.loads(results[1].stdout), results
            else:
                assert results[0].stdout == results[1].stdout, results
            return results[0].stdout

    output = check([], ["--environment"])
    assert check([], ["--environment", "--no-interpolate"]) == output
    assert "COMPOSE_PROJECT_NAME=demo\n" in output
    assert "Z=host\n" in output and "EMPTY=\n" in output
    assert "VALUE=x=y $Z\n" in output and "UNUSED=yes\n" in output
    assert "SERVICE_ONLY=" not in output
    for flags in (["--environment=true"], ["--environment", "--format", "json"],
                  ["--dry-run", "--environment"], ["--environment", "--no-normalize"],
                  ["--environment", "app"],
                  ["--environment", "-o", "unused.txt"]):
        assert check([], flags) == output
    assert not (cwd / "unused.txt").exists()
    assert check([], ["--environment", "--services"]) == "app\n"
    assert check([], ["--environment", "-q"]) == ""
    assert "COMPOSE_PROJECT_NAME=chosen\n" in check(["-p", "chosen"], ["--environment"])
    explicit = check(["--env-file", "first.env", "--env-file", "second.env"], ["--environment"])
    assert "ORDER=second\n" in explicit and "REF=host\n" in explicit
    assert "UNUSED=" not in explicit
    configured = check([], ["--environment"], {"COMPOSE_ENV_FILES": "first.env,second.env"})
    assert "ORDER=second\n" in configured and "UNUSED=" not in configured
    assert "UNUSED=" not in check([], ["--environment"], {"COMPOSE_DISABLE_ENV_FILE": "1"})
    check([], ["--environment=false", "--format", "json"])
    check([], ["--environment=invalid"], invalid=True)
    check([], ["--environment", "unknown"], invalid=True)
    (cwd / "service.env").unlink()
    check([], ["--environment"], invalid=True)
    assert check([], ["--environment", "--no-env-resolution"]) == output
    check([], ["--environment", "--no-normalize"], invalid=True)
    assert check([], ["--environment", "--no-normalize", "--no-env-resolution"]) == output
    project.write_text("services: [")
    check([], ["--environment"], invalid=True)
    project.write_text("name: demo\nservices: {app: {image: alpine, depends_on: [db]}, db: {image: alpine}}\n")
    check([], ["--environment", "app"])
    env.pop("PWD")
    (cwd / ".env").write_text("PWD=ignored\nREF=$PWD\n")
    output = check([], ["--environment"])
    assert check([], ["--environment", "--no-interpolate"]) == output
    assert f"PWD={cwd.resolve()}\n" in output and f"REF={cwd.resolve()}\n" in output
    print("Matched config environment, precedence, selection and errors")


def compare_variables(docker, wick, directory):
    cwd = directory / "variable-report"
    cwd.mkdir()
    (cwd / "compose.yaml").write_text("""
name: ${PROJECT_NAME:-demo}
x-extra: "$EXTENSION"
include: [included.yaml]
services:
  app:
    extends: {file: base.yaml, service: base}
    image: "${REPLACED:-alpine}"
    environment:
      - PLAIN=$PLAIN
      - REQUIRED=${REQUIRED:?set $MESSAGE}
      - DUP=$REQUIRED
      - NEST=${OUTER:-${INNER:-fallback}}
      - ALT=${ALTERNATE:+yes}
      - ESCAPED=$$ESCAPED
      - PASS
      - "$LIST_KEY=value"
      - OVERRIDE=$OLD
    env_file: missing.env
  hidden: {image: "$PROFILE", profiles: [dev]}
""")
    (cwd / "base.yaml").write_text('services: {base: {command: "$INHERITED"}}')
    (cwd / "included.yaml").write_text('x-extra: "$IGNORED"\nservices: {included: {image: "$INCLUDED"}}')
    (cwd / "override.yaml").write_text(
        'services: {app: {image: "${IMAGE:-busybox}", environment: ["OVERRIDE=$NEW"]}}')
    (cwd / ".env").write_text("PLAIN=actual\nUNUSED=unused\n")
    args = ["-f", "compose.yaml", "-f", "override.yaml", "config", "--variables"]

    def check(flags=(), invalid=False):
        results = [subprocess.run([*cli, *args, *flags], cwd=cwd, capture_output=True,
                                  text=True, timeout=15) for cli in (docker, wick)]
        if invalid:
            assert all(r.returncode > 0 and not r.stdout for r in results), results
        else:
            assert all(r.returncode == 0 for r in results), results
        return results

    def table_rows(output):
        lines = output.splitlines()
        assert lines[0].split() == ["NAME", "REQUIRED", "DEFAULT", "VALUE", "ALTERNATE", "VALUE"]
        return sorted(re.split(r" {2,}", line.rstrip()) for line in lines[1:])

    baseline = check()
    assert table_rows(baseline[0].stdout) == table_rows(baseline[1].stdout), baseline
    for flags in (["--variables=true"], ["--format", "table"], ["unknown"],
                  ["-q"], ["-o", "unused"], ["--dry-run"], ["--environment"],
                  ["--no-interpolate"], ["--no-path-resolution"], ["--no-env-resolution"],
                  ["--no-consistency"], ["--lock-image-digests"], ["--resolve-image-digests"]):
        results = check(flags)
        assert all(table_rows(r.stdout) == table_rows(baseline[0].stdout) for r in results), results
    assert not (cwd / "unused").exists()
    results = check(["--format", "json"])
    expected, actual = (json.loads(r.stdout) for r in results)
    assert expected == actual, results
    assert set(actual) == {"EXTENSION", "INCLUDED", "INHERITED", "IMAGE", "PLAIN",
                           "REQUIRED", "MESSAGE", "OUTER", "INNER", "ALTERNATE", "PROFILE",
                           "LIST_KEY", "NEW"}
    assert actual["REQUIRED"]["Required"]
    assert actual["OUTER"]["DefaultValue"] == "${INNER:-fallback}"
    assert actual["ALTERNATE"]["PresenceValue"] == "yes"
    results = check(["--format", "json", "--no-normalize"])
    assert json.loads(results[0].stdout) == json.loads(results[1].stdout), results
    assert "PROJECT_NAME" in json.loads(results[1].stdout)
    check(["--format", "bogus"], invalid=True)
    check(["--variables=invalid"], invalid=True)
    check(["--services"], invalid=True)
    (cwd / "compose.yaml").write_text('services: {app: {image: "${IMAGE:-alpine}"}}')
    (cwd / "override.yaml").write_text("services: {}")
    results = check(["--format", "yaml"])
    assert results[0].stdout == ('IMAGE:\n    name: IMAGE\n    defaultvalue: alpine\n'
                                 '    presencevalue: ""\n    required: false\n')
    assert results[1].stdout == ('"IMAGE":\n    name: "IMAGE"\n    defaultvalue: "alpine"\n'
                                 '    presencevalue: ""\n    required: false\n')
    for flags in (["--services"], ["--services", "unknown"], ["--images"],
                  ["--images", "app"], ["--networks"], ["--volumes"], ["--profiles"]):
        results = check(flags)
        assert results[0].stdout == results[1].stdout, results
    (cwd / "compose.yaml").write_text("services: {app: {image: alpine}}")
    (cwd / "override.yaml").write_text("services: {}")
    results = check(["--format", "json"])
    assert all(json.loads(r.stdout) == {} for r in results)
    results = check(["--variables=false", "--format", "json"])
    assert json.loads(results[0].stdout) == json.loads(results[1].stdout), results
    (cwd / "compose.yaml").write_text("services: [")
    check(invalid=True)
    print("Matched config variables, merged templates, output formats, selectors and errors")


def compare_consistency(docker, wick, directory):
    cwd = directory / "consistency"
    cwd.mkdir()
    file = cwd / "compose.yaml"
    cases = {
        "missing-image": "services: {a: {}}",
        "empty-image": 'services: {a: {image: ""}}',
        "disabled-dependency": "services: {a: {image: alpine, depends_on: [b]}, b: {image: alpine, profiles: [dev]}}",
        "missing-dependency": "services: {a: {image: alpine, depends_on: [missing]}}",
        "cycle": "services: {a: {image: alpine, depends_on: [b]}, b: {image: alpine, depends_on: [a]}}",
        "missing-resources": "services: {a: {image: alpine, networks: [net], volumes: [data:/data], secrets: [key]}}",
        "build-reference": "services: {a: {build: {additional_contexts: [base=service:missing], secrets: [key]}}}",
        "dockerfiles": "services: {a: {build: {dockerfile: Dockerfile, dockerfile_inline: FROM alpine}}}",
        "named-scale": "services: {a: {image: alpine, scale: 2, container_name: app}}",
        "negative-scale": "services: {a: {image: alpine, scale: -1}}",
        "network-mode": "services: {a: {image: alpine, network_mode: host, networks: [default]}}",
        "health-test": "services: {a: {image: alpine, healthcheck: {test: [BOGUS, x]}}}",
        "watch-target": "services: {a: {image: alpine, develop: {watch: [{path: ., action: sync}]}}}",
        "mount-conflict": "services: {a: {image: alpine, tmpfs: [/tmp], volumes: [{type: volume, source: data, target: /tmp}]}}\nvolumes: {data: {}}",
    }
    for label, source in cases.items():
        file.write_text("name: demo\n" + source + "\n")
        for cli in (docker, wick):
            for flag in ([], ["--no-consistency=false"], ["--no-consistency", "--no-consistency=false"]):
                invoke(cli, ["config", "-q", *flag], cwd, invalid=True)
        for flag in ("--no-consistency", "--no-consistency=true"):
            args = ["config", "--format", "json", flag]
            expected, actual = [json.loads(invoke(cli, args, cwd).replace("/private/var/", "/var/"))
                                for cli in (docker, wick)]
            assert expected == actual, (label, args, expected, actual)
            for cli in (docker, wick):
                assert not invoke(cli, ["config", flag, "-q"], cwd)
    file.write_text("name: demo\nservices: {a: {image: alpine, depends_on: [missing], networks: [net], volumes: [data:/data]}}")
    for selector in ("--images", "--networks", "--volumes", "--profiles", "--hash=*"):
        args = ["config", "--no-consistency", selector]
        assert invoke(docker, args, cwd) == invoke(wick, args, cwd), args
    for cli in (docker, wick):
        invoke(cli, ["config", "--no-consistency", "--services"], cwd, invalid=True)
        invoke(cli, ["config", "--no-consistency", "--format", "json", "a"], cwd, invalid=True)
        invoke(cli, ["config", "--no-consistency=invalid"], cwd, invalid=True)
        invoke(cli, ["up", "--no-consistency"], cwd, invalid=True)
    file.write_text("name: demo\nservices: {a: {depends_on: [b]}, b: {depends_on: [a]}, c: {image: alpine}}")
    args = ["config", "--no-consistency", "--format", "json", "a"]
    assert json.loads(invoke(docker, args, cwd)) == json.loads(invoke(wick, args, cwd))
    for cli in (docker, wick):
        names = invoke(cli, ["config", "--no-consistency", "--services"], cwd)
        assert sorted(names.splitlines()) == ["a", "b", "c"]
    file.write_text("name: demo\nservices: {a: {image: alpine, networks: [net]}, b: {image: busybox, profiles: [dev]}}\nnetworks: {net: {}}")
    for selector in ("--services", "--networks", "--volumes"):
        args = ["config", "--no-consistency", selector, "missing"]
        assert invoke(docker, args, cwd) == invoke(wick, args, cwd)
    for selector in ("--images", "--profiles"):
        args = ["config", "--no-consistency", selector, "b"]
        assert invoke(docker, args, cwd) == invoke(wick, args, cwd)
    file.write_text("name: demo\nservices: {a: {image: alpine@sha256:" + "a" * 64 + ", depends_on: [missing]}}")
    args = ["config", "--no-consistency", "--lock-image-digests", "--format", "json"]
    assert json.loads(invoke(docker, args, cwd)) == json.loads(invoke(wick, args, cwd))
    args = ["config", "--no-consistency", "--environment"]
    env = {"PATH": os.environ["PATH"], "HOME": str(cwd), "PWD": str(cwd),
           "DOCKER_HOST": "unix:///nonexistent"}
    if docker == ["docker", "compose"]:
        env["DOCKER_CONFIG"] = os.environ.get("DOCKER_CONFIG", str(Path.home() / ".docker"))
        env["DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND"] = "docker"
    results = [subprocess.run([*cli, *args], cwd=cwd, env=env, capture_output=True,
                              text=True, timeout=15) for cli in (docker, wick)]
    assert all(result.returncode == 0 for result in results), results
    assert results[0].stdout == results[1].stdout, results
    file.write_text("name: demo\nservices: {a: {image: alpine}}")
    for cli in (docker, wick):
        baseline = invoke(cli, ["config", "--format", "json"], cwd)
        for flags in (["--no-consistency"], ["--no-consistency=false"],
                      ["--no-consistency=false", "--no-consistency=true"]):
            assert invoke(cli, ["config", "--format", "json", *flags], cwd) == baseline
    file.write_text("name: demo\nservices: {a: {env_file: [missing.env]}}")
    args = ["config", "--no-consistency", "--no-env-resolution", "--format", "json"]
    expected, actual = [json.loads(invoke(cli, args, cwd).replace("/private/var/", "/var/"))
                        for cli in (docker, wick)]
    assert expected == actual
    for cli in (docker, wick):
        invoke(cli, ["config", "--no-consistency", "-q"], cwd, invalid=True)
        invoke(cli, [*args, "-o", "unchecked.json"], cwd)
        assert json.loads((cwd / "unchecked.json").read_text().replace("/private/var/", "/var/")) == expected
        (cwd / "unchecked.json").unlink()
        file.write_text("services: [bad]")
        invoke(cli, ["config", "--no-consistency", "-q"], cwd, invalid=True)
        file.write_text("name: demo\nservices: {a: {env_file: [missing.env]}}")
    print("Matched config consistency bypass, normalization, selectors and strict defaults")


def compare_path_resolution(docker, wick, directory):
    cwd = directory / "paths"
    sub = cwd / "project"
    sub.mkdir(parents=True)
    for location, value in ((cwd, "cwd"), (sub, "project")):
        (location / "service.env").write_text(f"VALUE={value}\n")
        (location / "service.labels").write_text(f"source={value}\n")
    project = sub / "compose.yaml"
    project.write_text("""name: demo
services:
  app:
    build:
      context: ./src/../app
      additional_contexts: {local: ./lib}
    env_file: service.env
    label_file: service.labels
    volumes: ['./data:/data', '~/logs:/logs', '/tmp/data:/abs', 'cache:/cache']
    secrets: [key]
    develop: {watch: [{action: rebuild, path: ./src}]}
  default: {build: {dockerfile: project.Dockerfile}}
volumes: {cache: {}}
secrets: {key: {file: ./key}}
""")

    def check(flags, invalid=False):
        command = ["-f", "project/compose.yaml", "config", *flags]
        result = [invoke(cli, command, cwd, invalid) for cli in (docker, wick)]
        if "--format" in flags:
            result = [json.loads(output) for output in result]
        elif "--services" in flags:
            result = [sorted(output.splitlines()) for output in result]
        assert result[0] == result[1], (flags, result)
        return result[0]

    no_paths = ["--no-path-resolution"]
    full = ["--format", "json"]
    resolved = check(full)
    relative = check(full + no_paths)
    assert relative["services"]["app"]["environment"]["VALUE"] == "cwd"
    assert resolved["services"]["app"]["environment"]["VALUE"] == "project"
    assert relative["services"]["app"]["build"]["context"] == "./src/../app"
    assert relative["services"]["default"]["build"]["context"] == "."
    assert check(full + ["--no-path-resolution=false"]) == resolved
    assert check(full + no_paths + ["--no-path-resolution=false"]) == resolved
    assert check(full + no_paths + ["--no-env-resolution=false"]) == relative
    for flags in (full + no_paths + ["--no-env-resolution"],
                  no_paths + ["--hash", "*"], no_paths + ["--services"],
                  no_paths + ["-q"]):
        check(flags)
    for cli in (docker, wick):
        invoke(cli, ["-f", "project/compose.yaml", "config", *no_paths,
                     "--format", "json", "-o", "result.json"], cwd)
        assert json.loads((cwd / "result.json").read_text()) == relative
        invoke(cli, ["-f", "project/compose.yaml", "config",
                     "--no-path-resolution=invalid"], cwd, invalid=True)
    (cwd / "service.env").unlink()
    check(no_paths + ["-q"], invalid=True)
    check(no_paths + ["-q", "--no-env-resolution"])
    check(["-q"])
    print("Matched config path resolution, cwd reads, selectors, hashes and output")


def compare(wick, cwd):
    reference = os.environ.get("WICK_COMPOSE_REFERENCE")
    docker = [str(Path(reference).resolve())] if reference else ["docker", "compose"]
    version = invoke(docker, ["version"], cwd).strip()
    print(version, flush=True)
    evidence = {"reference": version, "projects": {}, "rejected": []}
    file = cwd / "compose.yaml"
    (cwd / ".env").write_text("""WICK_TEST_PASS=project
WICK_TEST_EMPTY=
WICK_TEST_TAG=3
WICK_TEST_QUOTED='literal $NAME'
WICK_TEST_SHELL=ignored
""")
    (cwd / "first.env").write_text("WICK_TEST_PASS=first\nWICK_TEST_TAG=4\n")
    (cwd / "second.env").write_text("WICK_TEST_PASS=last\nWICK_TEST_REF=$WICK_TEST_TAG\n")
    (cwd / "service.env").write_text(r"""# comment
export LOCAL=first
EXPLICIT=from-file
REF=$LOCAL
QUOTED="line\nnext" # comment
HASH=abc#123
SINGLE='literal $VAR'
MULTI='first
second'
""")
    (cwd / "override.env").write_text("FROM_FIRST=$LOCAL\nLOCAL=last\n")
    (cwd / "raw.env").write_text('RAW="a $LOCAL" # literal\n')
    (cwd / "bad.env").write_text("BROKEN='unterminated")
    (cwd / "profiles.env").write_text("COMPOSE_PROFILES=ci,debug\n")
    (cwd / "one.labels").write_text(
        '# Labels\nenv=file\nfirst="hello world"\nsecret=$WICK_TEST_SHELL\nlevel=one\n')
    (cwd / "two.labels").write_text('level=two\ncopy=$first\nenv=second\n')
    for name, text in CASES.items():
        evidence["projects"][name] = {"modes": [], "service_fields": []}
        file.write_text(text)
        args = ["-p", "override", "-f", file.name] if name == "override" else []
        if name == "explicit-files":
            args = ["--env-file", "first.env", "--env-file=second.env"]
        modes = [["--format", "json"], ["--services"], ["--images"], ["--volumes"], ["--networks"], ["-q"], ["--hash", "*"]]
        if name.startswith("profiles-"):
            modes.append(["--profiles"])
            args = {
                "profiles-all": ["--profile", "*"],
                "profiles-repeat": ["--profile=ci", "--profile", "debug"],
                "profiles-env": ["--env-file", "profiles.env"],
                "profiles-override": ["--env-file", "profiles.env", "--profile", "dev"],
            }.get(name, [])
        if name == "no-normalize":
            modes.extend([["--format", "json", "--no-normalize"],
                          ["--format", "json", "--no-normalize=false"],
                          ["--format", "json", "--no-normalize", "--no-env-resolution"],
                          ["--format", "json", "--no-normalize", "--no-env-resolution=false"],
                          ["--format", "json", "--no-normalize", "--no-normalize=false"]])
            modes.extend([mode + ["--no-normalize"] for mode in modes[:7]
                          if mode[0] != "--format"])
            modes.append(["--profiles", "--no-normalize"])
        if name == "image-pull-policies":
            modes.append(["--format", "json", "--dry-run"])
        if name in ("variables", "labels", "develop"):
            modes.append(["--format", "json", "--no-path-resolution"])
            modes.append(["--hash", "*", "--no-path-resolution"])
        if name in ("variables", "labels"):
            modes.append(["--format", "json", "--no-env-resolution"])
            modes.append(["--hash", "*", "--no-env-resolution"])
        for flags in modes:
            command = [*args, "config", *flags]
            outputs = [invoke(cli, command, cwd) for cli in (docker, wick)]
            if flags[0] == "--format":
                outputs = [json.dumps(json.loads(s), sort_keys=True, indent=2) for s in outputs]
            else:
                outputs = ["\n".join(sorted(s.splitlines())) for s in outputs]
            if outputs[0] != outputs[1]:
                diff = difflib.unified_diff(*(s.splitlines() for s in outputs), "docker", "wick")
                raise AssertionError(f"{name} {flags}\n" + "\n".join(diff))
            evidence["projects"][name]["modes"].append(flags)
            if flags == ["--format", "json"]:
                services = json.loads(outputs[0]).get("services", {})
                evidence["projects"][name]["service_fields"] = sorted({
                    key for service in services.values() for key in service})
    # The default network is only valid without normalization if declared.
    file.write_text("name: demo\nservices: {app: {image: alpine, networks: [default]}}\n")
    for cli in (docker, wick):
        for selector in ("-q", "--services", "--networks", "--volumes", "--images"):
            invoke(cli, ["config", "--no-normalize", selector], cwd, invalid=True)
        invoke(cli, ["config", "--no-normalize=false", "-q"], cwd)
    evidence["rejected"].append("config-no-normalize-undefined-default")

    # Hash selection validates every requested name before writing stdout.
    file.write_text("""name: demo
services:
  z: {image: alpine, stdin_open: false, mem_limit: 0}
  a: {image: alpine, depends_on: [z], scale: 2, pull_policy: always}
  dev: {image: alpine, profiles: [dev], cpus: 0.000000001, environment: {Z: last, A: '$$VALUE<&'}}
""")
    for args in (
        ["--hash", "*"], ["--hash=z,a"], ["--hash", "z,z"],
        ["--hash", "z,*"], ["--hash", "*", "missing"],
        ["--hash", "*", "--output", "hash-output.txt"],
        ["--hash", "*", "--format", "json"], ["--hash", "*", "--services"],
    ):
        expected, actual = [invoke(cli, ["config", *args], cwd) for cli in (docker, wick)]
        if "--services" in args:
            assert sorted(expected.splitlines()) == sorted(actual.splitlines())
        else:
            assert expected == actual, (args, expected, actual)
    assert not (cwd / "hash-output.txt").exists()
    assert invoke(wick, ["config", "--hash", "z,a"], cwd) == (
        "a 1401a92039735b8870d9d445faadb5d72e9aa67ac7e0da35dfd665f96546bc41\n"
        "z 1401a92039735b8870d9d445faadb5d72e9aa67ac7e0da35dfd665f96546bc41\n"
    )
    args = ["--profile", "dev", "config", "--hash", "dev"]
    assert invoke(docker, args, cwd) == invoke(wick, args, cwd)
    for name in ("missing", "dev", "z,missing", "z,"):
        for cli in (docker, wick):
            invoke(cli, ["config", "--hash", name], cwd, invalid=True)
    evidence["rejected"].append("config-hash-unknown-service")
    # Resource selectors skip missing service env files and omit inactive resources.
    file.write_text("""name: probe
services:
  app:
    image: alpine
    volumes: [data:/data]
    env_file: missing.env
  dev:
    image: alpine
    profiles: [dev]
    volumes: [cache:/cache]
volumes:
  data: {}
  cache: {}
  unused: {}
""")
    for args in ([], ["--profile", "dev"]):
        for selector in ("--volumes", "--networks"):
            command = [*args, "config", selector]
            expected, actual = [sorted(invoke(cli, command, cwd).splitlines())
                                for cli in (docker, wick)]
            assert expected == actual, (command, expected, actual)
    for name, text in INVALID.items():
        file.write_text(text)
        for cli in (docker, wick):
            invoke(cli, ["config", "--format", "json"], cwd, invalid=True)
        evidence["rejected"].append(name)
    # No daemon required. Build arguments use project inputs, never the
    # resolved container environment. Missing runtime files must not block Bake.
    file.write_text("""name: demo
services:
  app:
    image: alpine
    env_file: missing.env
    build:
      args: [WICK_TEST_PASS, WICK_TEST_MISSING, TAG=$WICK_TEST_TAG]
      dockerfile_inline: |
        FROM alpine
        RUN echo "$$HOME"
""")
    result = invoke(wick, ["build", "--print", "--build-arg", "WICK_TEST_SHELL"], cwd)
    target = json.loads(result)["target"]["svc-0-app"]
    assert target["args"] == {"WICK_TEST_PASS": "project", "TAG": "3", "WICK_TEST_SHELL": "shell"}
    assert 'echo "$HOME"' in target["dockerfile-inline"]
    for flag, expected in (("--check", "lint"), ("--check=false", None)):
        for cli in (docker, wick):
            doc = json.loads(invoke(cli, ["build", "--print", flag, "app"], cwd))
            target = next(iter(doc["target"].values()))
            assert target.get("call") == expected, (cli, flag, target)
    # Compose prints YAML attestations; CLI overrides are applied by the solve.
    file.write_text("""name: demo
services:
  app:
    image: test/image:attested
    build: {sbom: true, provenance: mode=max}
""")
    for cli in (docker, wick):
        for flags in ([], ["--sbom=false", "--provenance=false"], ["--push"]):
            doc = json.loads(invoke(cli, ["build", "--print", "app", *flags], cwd))
            target = next(iter(doc["target"].values()))
            assert target["attest"] == ["type=provenance,mode=max", "type=sbom"]
            assert target["output"] == ["type=registry" if "--push" in flags else "type=docker"]
        invoke(cli, ["build", "--print", "--sbom"], cwd, invalid=True)
    # The hidden legacy compression switch does not change Bake output.
    for cli in (docker, wick):
        baseline = json.loads(invoke(cli, ["build", "--print", "app"], cwd))
        for flag in ("--compress", "--compress=true", "--compress=false"):
            actual = json.loads(invoke(cli, ["build", "--print", flag, "app"], cwd))
            assert actual == baseline, (cli, flag, actual)
        invoke(cli, ["build", "--print", "--compress=invalid", "app"], cwd, invalid=True)
    # Legacy intermediate-container cleanup is handled by BuildKit.
    for cli in (docker, wick):
        baseline = json.loads(invoke(cli, ["build", "--print", "app"], cwd))
        for flag in ("--force-rm", "--force-rm=true", "--force-rm=false"):
            actual = json.loads(invoke(cli, ["build", "--print", flag, "app"], cwd))
            assert actual == baseline, (cli, flag, actual)
        invoke(cli, ["build", "--print", "--force-rm=invalid", "app"], cwd, invalid=True)
    # Legacy no-rm leaves the Bake plan unchanged for either boolean value.
    for cli in (docker, wick):
        baseline = json.loads(invoke(cli, ["build", "--print", "app"], cwd))
        for flag in ("--no-rm", "--no-rm=true", "--no-rm=false"):
            actual = json.loads(invoke(cli, ["build", "--print", "app", flag], cwd))
            assert actual == baseline, (cli, flag, actual)
        invoke(cli, ["build", "--print", "--no-rm=invalid", "app"], cwd, invalid=True)
    # Classic-builder memory is validated but has no effect on the Bake document.
    for cli in (docker, wick):
        baseline = json.loads(invoke(cli, ["build", "--print", "app"], cwd))
        for flags in (["--memory", "0"], ["--memory=64m"], ["-m", "1.5GiB"],
                      ["-m32MB"], ["-m=1e3"], ["--memory=1 mb"],
                      ["--memory=1", "--memory=2k"], ["--memory=+1"],
                      ["--memory=0x_1p2"], ["--memory=NaN b"]):
            actual = json.loads(invoke(cli, ["build", "--print", "app", *flags], cwd))
            assert actual == baseline, (cli, flags, actual)
        for flags in (["--memory"], ["--memory="], ["-m-1"], ["--memory=bad"],
                      ["--memory=1ki"], ["--memory=1.2.3m"], ["--memory=1m "],
                      ["--memory=1e309"], ["--memory=0x1"], ["--memory=0x_.1p2"],
                      ["--memory=bad", "--memory=1m"]):
            invoke(cli, ["build", "--print", "app", *flags], cwd, invalid=True)
    # Compose chooses an exporter per service, even for linked build contexts.
    file.write_text("""name: demo
services:
  app:
    image: test/demo:app
    build:
      context: .
      tags: [test/demo:extra]
      additional_contexts: {base: 'service:base'}
  base: {build: {context: ., tags: ['test/demo:base']}}
  dependent: {build: ., depends_on: [worker]}
  worker: {image: 'test/demo:worker', build: .}
  external: {image: alpine}
""")
    cases = (
        ([], {"app": "type=docker", "base": "type=docker"}),
        (["--push"], {"app": "type=registry", "base": "type=docker"}),
        (["--push=true"], {"app": "type=registry", "base": "type=docker"}),
        (["--push", "--push=false"], {"app": "type=docker", "base": "type=docker"}),
        (["--push", "--check"], {"app": None, "base": None}),
    )
    for flags, expected in cases:
        for cli in (docker, wick):
            doc = json.loads(invoke(cli, ["build", "--print", *flags, "app"], cwd))
            targets = {key.split("-", 2)[-1]: value for key, value in doc["target"].items()}
            assert {key: value.get("output", [None])[0] for key, value in targets.items()} == expected, (cli, flags, targets)
            assert set(targets["app"]["tags"]) == {"test/demo:app", "test/demo:extra"}
    for cli in (docker, wick):
        invoke(cli, ["build", "--print", "--push=invalid", "app"], cwd, invalid=True)
    for cli in (docker, wick):
        doc = json.loads(invoke(cli, ["build", "--print", "--push", "--with-dependencies", "dependent"], cwd))
        targets = {key.split("-", 2)[-1]: value["output"][0] for key, value in doc["target"].items()}
        assert targets == {"dependent": "type=docker", "worker": "type=registry"}
    # Registry-only exports may use a private authority, unlike local images.
    file.write_text("services: {app: {image: '127.0.0.1:5019/test/image:dev', build: .}}\n")
    for cli in (docker, wick):
        doc = json.loads(invoke(cli, ["build", "--print", "--push", "app"], cwd))
        assert next(iter(doc["target"].values()))["output"] == ["type=registry"]
    invoke(wick, ["build", "--print", "--push=false", "app"], cwd, invalid=True)

    file.write_text("""name: demo
services:
  tool:
    profiles: [dev]
    build:
      context: .
      additional_contexts: [foundation=service:base]
    depends_on: [worker]
  worker: {profiles: [dev], build: .}
  base: {profiles: [dev], build: ., env_file: missing.env}
  peer: {profiles: [dev], build: .}
""")
    for flags, expected in [([], {"tool", "base"}), (["--with-dependencies"], {"tool", "base", "worker"})]:
        doc = json.loads(invoke(wick, ["build", "--print", *flags, "tool"], cwd))
        assert {key.split("-", 2)[2] for key in doc["target"]} == expected
    # Pinned images and build-only services can be locked without a daemon.
    file.write_text("services:\n  app: {image: alpine:3@sha256:" + "a" * 64 +
                    "}\n  build: {build: .}\n  dev: {profiles: [dev], image: alpine:3@sha256:" +
                    "b" * 64 + "}\n")
    for flags in ([], ["app"], ["build"], ["--no-interpolate"], ["--no-interpolate", "app"],
                  ["--no-normalize"], ["--no-normalize", "app"]):
        args = ["config", "--lock-image-digests", "--format", "json", *flags]
        expected, actual = [json.loads(invoke(cli, args, cwd)) for cli in (docker, wick)]
        assert expected == actual, (args, expected, actual)
    for cli in (docker, wick):
        invoke(cli, ["config", "--lock-image-digests=invalid"], cwd, invalid=True)
    # Full resolution retains the normalized model, including dependencies,
    # build-only services and escaped command values, without a daemon for pins.
    pin = "sha256:" + "a" * 64
    file.write_text(f"""name: demo
services:
  app:
    image: alpine:3@{pin}
    command: [echo, "$$HOME"]
    depends_on: [build]
  build: {{build: .}}
  disabled: {{image: missing, profiles: [dev]}}
""")
    for flags in ([], ["app"], ["build"], ["--lock-image-digests"],
                  ["--lock-image-digests", "--resolve-image-digests=false"],
                  ["--no-consistency", "app"], ["--resolve-image-digests=false"],
                  ["--resolve-image-digests=false", "--resolve-image-digests"]):
        args = ["config", "--resolve-image-digests", "--format", "json", *flags]
        expected, actual = [json.loads(invoke(cli, args, cwd).replace("/private/var/", "/var/"))
                            for cli in (docker, wick)]
        assert expected == actual, (args, expected, actual)
    for flags in ([], ["--format", "yaml"]):
        args = ["config", "--resolve-image-digests", *flags, "-o", "resolved.yaml"]
        models = []
        for cli in (docker, wick):
            assert not invoke(cli, args, cwd)
            assert (cwd / "resolved.yaml").read_text().startswith("name: demo")
            rendered = invoke(docker, ["-f", "resolved.yaml", "config", "--format", "json"], cwd)
            models.append(json.loads(rendered.replace("/private/var/", "/var/")))
        assert models[0] == models[1], models
    for cli in (docker, wick):
        assert not invoke(cli, ["config", "--resolve-image-digests", "-q"], cwd)
        invoke(cli, ["config", "--resolve-image-digests=invalid"], cwd, invalid=True)
        invoke(cli, ["config", "--resolve-image-digests", "unknown"], cwd, invalid=True)
    assert sorted(invoke(docker, ["config", "--resolve-image-digests", "--images"], cwd).splitlines()) == sorted(
        invoke(wick, ["config", "--resolve-image-digests", "--images"], cwd).splitlines())
    compare_layers(docker, wick, cwd)
    compare_extends(docker, wick, cwd)
    compare_include(docker, wick, cwd)
    compare_output(docker, wick, cwd)
    compare_environment(docker, wick, cwd)
    compare_variables(docker, wick, cwd)
    compare_consistency(docker, wick, cwd)
    compare_path_resolution(docker, wick, cwd)
    compare_no_interpolate(docker, wick, cwd, evidence)
    if destination := os.environ.get("WICK_COMPAT_RESULTS"):
        Path(destination).write_text(json.dumps(evidence, sort_keys=True, indent=2) + "\n")
    print(f"Matched {len(CASES)} projects across 6 config modes and {len(INVALID)} errors")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        compare([str(Path(sys.argv[1]).resolve()), "compose"], Path(directory))
