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
    "providers": """name: demo
services:
  database:
    provider:
      type: example
      options: {count: 2, enabled: true, region: [west, east], skip: []}
  cache:
    provider: {type: other}
    image: alpine
  web:
    image: nginx
    depends_on: [database]
""",
    "build-platforms": """name: demo
services:
  app: {image: demo/app, platform: linux/arm64, build: {context: ., platforms: [linux/amd64, linux/arm64]}}
  worker: {image: demo/worker, platform: linux/amd64, build: .}
  native: {image: demo/native, build: {context: ., platforms: [linux/arm64/v8]}}
  defaulted: {image: demo/default, build: {context: ., platforms: []}}
""",
    "shared-memory-defaults": """name: demo
services:
  app: {image: alpine, shm_size: 0b, build: {context: ., shm_size: 0}}
  large: {image: alpine, shm_size: 128m}
  small: {image: alpine, shm_size: 1}
  scaled:
    image: alpine
    mem_limit: 1.5e1MiB
    mem_reservation: 8e0m
    memswap_limit: "2.4E+1 MiB"
    shm_size: "4.096e3"
    build: {context: ., shm_size: 1e-1MiB}
    volumes: [{type: tmpfs, target: /cache, tmpfs: {size: 4e0m}}]
""",
    "named-capability-drops": """name: demo
services:
  app:
    image: alpine
    cap_add: [NET_BIND_SERVICE]
    cap_drop: [cap_chown, NET_RAW, SYS_ADMIN, SETFCAP, BPF, NET_RAW]
  worker:
    image: alpine
    cap_drop: [ALL, SYS_NICE]
""",
    "build-permissions": """name: demo
services:
  app:
    build:
      context: .
      privileged: true
      network: host
      entitlements: [network.host, security.insecure, network.host]
""",
    "resource-metadata": """name: demo
services:
  app: {image: alpine, configs: [settings, shared, local], secrets: [token, common, key]}
configs:
  settings: {external: true}
  shared: {external: {name: outside}}
  local: {content: hello, template_driver: golang, external: false, x-context: {stage: dev}}
secrets:
  token: {external: true, name: session, x-note: private}
  common: {external: {name: private}}
  key: {environment: API_KEY, driver: vault, driver_opts: {version: 2}, template_driver: golang}
""",
    "no-normalize": """name: demo
services:
  app:
    image: alpine
    command: echo hello
    pull_policy: if_not_present
    build: {args: [WICK_TEST_SHELL, WICK_TEST_ABSENT, FIXED=value]}
    env_file: service.env
    environment: [WICK_TEST_SHELL]
    volumes: [data:/data/, './foo:/temp/../foo', {type: volume, source: data, target: /long/}, {type: tmpfs, target: /tmp//work/}]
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
  daily: {image: alpine, pull_policy: daily}
  weekly: {image: alpine, pull_policy: weekly}
  timed: {image: alpine, pull_policy: every_2d3h15m, pull_refresh_after: 3h, read_only: true, user: "1000", umask: "0027"}
  refresh: {image: alpine, pull_policy: refresh}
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
    x-develop:
      watch:
        - {action: sync, path: ./legacy, target: /legacy, x-initialSync: true}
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
        - {action: sync, path: ./foo, target: /foo, initial_sync: false, x-initialSync: true}

        - {action: sync+restart, path: config, target: /settings}
        - {action: rebuild, path: Dockerfile}
""",
    "yaml-documents": """name: initial
services:
  app:
    image: alpine
    user: !!str 1001
    command: [old]
    environment: {OLD: old, KEEP: yes}
    env_file: [first.env, second.env]
    networks: {default: {aliases: [app-a], link_local_ips: [169.254.1.1]}}
networks: {default: {ipam: {config: [{subnet: 172.25.0.0/24, gateway: 172.25.0.9}]}}}
---
name: demo
services:
  app:
    command: [!reset null, !override echo, !!str true]
    environment: {OLD: !reset "${UNSET_WICK_RESET:?ignored}", ADDED: !override null}
    env_file: [{path: first.env, required: false}]
    networks: {default: {aliases: [app-a, app-b], link_local_ips: [169.254.1.1]}}
networks: {default: {ipam: {config: [{subnet: 172.25.0.0/24}]}}}
---
services:
  worker: {image: busybox, command: [!reset old, worker]}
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
  disabled: {image: alpine, restart: none}
  recurring: {image: alpine, restart: any}
  signed: {image: alpine, restart: "on-failure:+03"}
  unlimited: {image: alpine, restart: "on-failure:"}
  custom: {image: alpine, restart: custom}
  empty: {image: alpine, restart: ""}
""",
    "service-users": """name: demo
services:
  app: {image: alpine, user: "app:staff"}
  db: {image: alpine, user: "1234"}
  web: {image: alpine, user: "1001:1010"}
""",
    "external-driver": "name: demo\nservices: {app: {image: alpine}}\nnetworks: {default: {driver: bridge, external: true}}",
    "mount-limits": """name: demo
services:
  app:
    image: alpine
    shm_size: 8m
    storage_opt: {size: 32m}
    tmpfs: ["/tmp:size=4m,mode=0700", "/run:uid=123,gid=456,ro", "/cache:size=2m"]
  worker:
    image: alpine
    volumes:
      - {type: tmpfs, target: /tmp, tmpfs: {size: 8m, mode: 0755}}
      - {type: tmpfs, target: /var/cache/app, read_only: true, tmpfs: {mode: 0700, size: 32m}}
      - {type: tmpfs, target: /empty, read_only: false, tmpfs: {mode: 0, size: 0}}
    tmpfs: /scratch
""",
    "bridge-driver-options": """name: demo
services:
  web:
    image: alpine
    ports: ["8080:80", "0.0.0.0:8053:53/udp"]
    networks:
      default:
        driver_opts: {com.docker.network.endpoint.ifname: web0}
networks:
  default:
    driver: bridge
    driver_opts: {com.docker.network.bridge.host_binding_ipv4: 127.0.0.1}
""",
    "network-priorities": """name: demo
services:
  gateway:
    image: alpine
    networks:
      back: {priority: 10, interface_name: db0, mac_address: "02:42:ac:11:00:03"}
      front: {priority: 50, gw_priority: 1, interface_name: eth0}
  worker:
    image: alpine
    mac_address: "02:42:ac:11:00:04"
    networks: {back: {priority: 0, gw_priority: 3}, front: {gw_priority: -1}}
    pre_start:
      - command: echo prepare
        networks: {front: {gw_priority: 5}}
networks:
  back: {enable_ipv4: true, enable_ipv6: false, internal: false, attachable: false}
  front: {driver: bridge}
""",
    "external-resource-forms": """name: demo
services:
  web:
    image: alpine
    volumes: [shared:/shared, data:/data]
    secrets: [token]
    configs: [settings]
networks:
  default: {external: {x-note: shared}, name: "fleet:bridge"}
volumes:
  shared: {external: {}}
  data: {name: common, external: {name: common}}
secrets:
  token: {external: {}, name: ""}
configs:
  settings: {external: {name: settings}, name: settings}
""",
    "external-network-name": """name: demo
services: {web: {image: alpine}}
networks: {default: {external: {name: outside}}}
""",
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
    "service-links": """name: demo
services:
  web:
    image: alpine
    links: [db:sql, db, db:sql]
    external_links: [remote:cache]
    extra_hosts: ["other:192.0.2.20"]
    logging: {driver: local}
  db: {image: alpine, scale: 2}
""",
    "service-logging": """name: demo
services:
  web:
    image: alpine
    labels: {test: log}
    logging:
      driver: json-file
      options: {max-size: 10m, max-file: 3, mode: blocking, compress: "false"}
    mem_limit: 64M
  worker: {image: alpine, logging: {driver: local, options: {max-size: 4k}}}
  quiet: {image: alpine, logging: {driver: none}}
  defaults: {image: alpine, logging: {options: {max-size: 32k}}, storage_opt: {}}
  remote:
    image: alpine
    storage_opt: {size: 10G, custom: null, priority: 42}
    logging: {driver: syslog, options: {tag: null, port: 514, tls: "true"}}
""",
    "process-limits": """name: demo
services:
  web:
    image: alpine
    init: true
    use_api_socket: true
    sysctls:
      - net.core.somaxconn=512
      - net.ipv4.tcp_keepalive_time=60
      - net.ipv4.ip_local_port_range=40000 65535
      - net.ipv4.ip_unprivileged_port_start=35000
      - net.ipv4.tcp_tw_reuse=2
      - net.ipv4.tcp_max_syn_backlog=2048
    group_add: [1000, staff]
    umask: "0027"
    ulimits:
      nofile: {soft: 1024, hard: 4096}
      nproc: 512
      core: 0
      locks: 100
      msgqueue: {soft: 4096, hard: 8192}
      nice: 0
      rss: 67108864
      rtprio: 0
      rttime: 500000
      sigpending: 64
  worker:
    image: alpine
    init: false
    use_api_socket: false
    umask: 0
    ulimits: {fsize: {soft: 0, hard: -1}, nofile: -1, rtprio: 20, custom: 42, core: 0}
""",
    "dual-stack": """name: demo
services:
  web:
    image: alpine
    networks:
      default:
        ipv6_address: "fd00:1234::2"
        link_local_ips: ["169.254.1.2", "fe80::20"]
networks:
  default:
    enable_ipv6: true
    ipam:
      driver: default
      x-owner: test
      options: {example: "123"}
      config:
        - subnet: 172.28.0.0/24
        - subnet: "fd00:1234::/64"
          x-zone: local
          gateway: "fd00:1234::1"
""",
    "network-drivers": """name: demo
services:
  app:
    image: alpine
    networks:
      default: {driver_opts: {priority: 3, mode: trunk}}
      spare: {}
networks:
  default:
    driver: macvlan
    driver_opts: {parent: eth0, mtu: 1450, weight: 1.5}
    ipam:
      driver: custom
      options: {zone: east}
      config:
        - {subnet: 10.0.0.0/8, gateway: 10.0.0.1}
        - {subnet: 192.168.0.0/16, aux_addresses: {router: 192.168.0.1}}
        - {gateway: "fd00::1", aux_addresses: {}}
  spare: {driver_opts: {}, ipam: {config: []}}
""",
    "multiple-address-pools": """name: demo
services:
  web:
    image: alpine
    networks:
      cache: {ipv4_address: 172.28.0.7, aliases: [front]}
      storage: {gw_priority: 1, aliases: [back]}
  db: {image: alpine, networks: [storage]}
networks:
  cache:
    internal: true
    attachable: true
    ipam:
      config: [{subnet: 172.28.0.0/24, gateway: 172.28.0.9}]
  storage:
    ipam:
      config: [{subnet: 172.29.0.0/24, ip_range: 172.29.0.64/26}]
""",
    "address-pool": """name: demo
services:
  web: {image: alpine}
  db:
    image: alpine
    networks:
      default: {ipv4_address: 172.28.0.65, link_local_ips: [169.254.1.2, 169.254.1.3]}
networks:
  default:
    ipam:
      config:
        - subnet: 172.28.0.0/24
          gateway: 172.28.0.1
          ip_range: 172.28.0.64/26
          aux_addresses: {router: 172.28.0.64}
""",
    "bridge-alias-scopes": """name: demo
services:
  app:
    image: alpine
    networks:
      cache: {aliases: [front, both], use_service_name_alias: false}
      storage: {aliases: [back, both], gw_priority: 1}
networks:
  cache: {internal: true, attachable: true}
  storage: {enable_ipv4: false, enable_ipv6: true}
""",
    "network-member-types": """name: demo
services:
  app:
    image: alpine
    networks:
      default:
        aliases: []
        ipv4_address: ""
        ipv6_address: ""
        mac_address: ""
        interface_name: ""
        priority: 2.75
        gw_priority: -1.25
        x-routing-note: local
    pre_start:
      - command: echo
        networks:
          default:
            priority: 3.5
  other:
    image: alpine
    networks:
      default:
        aliases: [a=b, a=c]
        ipv4_address: placeholder
        link_local_ips: [one, two, one]
""",
    "network-aliases": """name: demo
services:
  app_worker.dev:
    image: alpine
    networks:
      default:
        aliases: [web, api, api_worker, web.internal]
        use_service_name_alias: false
  other:
    image: alpine
    networks:
      default: {use_service_name_alias: true}
""",
    "named-network": """name: demo
networks:
  default: {name: "team-${WICK_TEST_SHELL}"}
services:
  api:
    image: alpine
    networks: [default]
    extra_hosts:
      - "dev.local:127.0.0.1,127.0.0.2"
      - ipv6:[::1]
      - host.docker.internal:host-gateway
  web:
    image: alpine
    networks: {default: {}}
    extra_hosts:
      peer: [192.0.2.3, 192.0.2.1]
      literal: "one,two"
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
    label_file: [one.labels, "-", two.labels]
    labels: [env=inline, flag, eq=a=b, foo.bar=$WICK_TEST_SHELL]
  job:
    image: alpine
    label_file: one.labels
    labels:
      env: changed
      empty:
      com.datadoghq.ad.logs: '[{"source":"test"}]'
  blank: {image: alpine, label_file: []}
  off: {profiles: [debug], image: alpine, label_file: ignored.labels}
""",
    "grant-targets": """name: grants
services:
  app:
    image: alpine
    configs: [old, keep, {source: next, target: /old, uid: alice, gid: staff, mode: 04755}]
    secrets: [old, keep, {source: next, target: /run/secrets/old, mode: "0400"}]
  portable:
    image: alpine
    configs: [{source: keep, target: relative, x-deploy: true, gid: ""}]
  blanks:
    image: alpine
    configs: [{source: keep, target: ""}]
    secrets: [{source: keep, target: "", x-team: build}]
    build: {secrets: [{source: keep, x-team: build, uid: ""}]}
  shared:
    image: alpine
    secrets: [keep, {source: next, target: keep}, {source: next, target: /etc/key, uid: alice}]
    build: {secrets: [keep, {source: next, target: keep}]}
  empty: {image: alpine, configs: [], secrets: [], build: {secrets: []}}
configs: {old: {file: ./old}, keep: {file: ./keep}, next: {file: ./new}}
secrets: {old: {file: ./old}, keep: {file: ./keep}, next: {file: ./new}}
""",
    "build-pairs": """name: buildpairs
services:
  app:
    image: alpine
    build:
      labels: [flag, team=old, team=new, "assignment=a=b"]
      tags: [demo:one, demo:two, demo:one]
      args: [A=old, WICK_TEST_SHELL, A=final, MISSING_TEST_ARG, EMPTY=]
  mapped:
    build:
      labels: {flag: null, enabled: true, version: 3}
      args: {WICK_TEST_SHELL: null, MISSING_TEST_ARG: null, EMPTY: "", COUNT: 2}
  empty:
    build: {labels: [], tags: [], args: []}
""",
    "mount-targets": """name: mounts
services:
  app:
    image: alpine
    volumes:
      - old:/work//data
      - /scratch/./cache/
      - current:/work/tmp/../data:ro
      - {type: tmpfs, target: /tmp//work/./}
      - {type: image, source: alpine, target: /tools/lib/../bin/}
      - {type: bind, source: ./src, target: /srv//app/.}
      - {type: volume, source: current, target: /state/dir/..}
  portable:
    image: alpine
    volumes: [/a, /b, /c, /d, /e, /f, /g, /h, /i]
    tmpfs: [/first, /second, /third, /fourth, /fifth]
volumes: {old: {}, current: {}}
""",
    "reference-metadata": """name: references
services:
  db: {image: alpine}
  app:
    image: alpine
    links: ["db:legacy+name"]
    external_links: ["legacy:cache:test"]
    volumes_from: [db:ro, container:backend:other]
  worker: {image: alpine, volumes_from: ["db:ro:z"]}
""",
    "ipc-sidecars": """name: sharedmemory
services:
  db: {image: alpine, scale: 2, ipc: shareable, shm_size: 8m}
  side: {image: alpine, pid: "service:db", ipc: "service:db", network_mode: "service:db"}
  reader: {image: alpine, ipc: "service:db", volumes_from: [db:ro]}
  sharedpid: {image: alpine, pid: "service:db", volumes_from: [db]}
  sharednet: {image: alpine, network_mode: "service:db", volumes_from: [db]}
  shareduts: {image: alpine, uts: "service:db", volumes_from: [db]}
  explicitdep: {image: alpine, pid: "service:db", volumes_from: [db], depends_on: [db]}
  writer: {image: alpine, ipc: "service:db", depends_on: {db: {condition: service_healthy}}}
  isolated: {image: alpine, ipc: private}
  explicit: {image: alpine, pid: "container:sharedmemory-db-2", ipc: "container:sharedmemory-db-2", network_mode: "container:sharedmemory-db-2"}
""",
    "network-sidecars": """name: sidecars
services:
  api: {image: alpine, container_name: web}
  proxy: {image: busybox, network_mode: "service:api"}
  logger:
    image: alpine
    network_mode: service:api
    depends_on: {api: {condition: service_healthy}}
""",
    "health-overrides": """name: demo
services:
  muted: {image: alpine, healthcheck: {test: [CMD, echo], disable: true, retries: 0, timeout: 5s}}
  inherited: {image: alpine, healthcheck: {test: [], retries: "+03", x-note: local}}
  large: {image: alpine, healthcheck: {test: [CMD], retries: 65536}}
  fractional: {image: alpine, healthcheck: {retries: 1.9}}
  shell: {image: alpine, healthcheck: {test: [CMD-SHELL, echo, ignored]}}
  empty: {image: alpine, healthcheck: {test: ""}}
  fast: {image: alpine, healthcheck: {start_interval: 5s}}
""",
    "compound-durations": """name: demo
services:
  app:
    image: alpine
    stop_grace_period: 1s900ms
    healthcheck:
      test: [CMD, "true"]
      interval: .5m
      timeout: 1ms123us4ns
      start_period: 1w2d
      start_interval: 1.25s
  db:
    image: alpine
    stop_grace_period: 1.5m
    healthcheck: {timeout: 1500ns, interval: 0s, start_period: -1s}
""",
    "boolean-spellings": """name: demo
services:
  app:
    image: alpine
    init: "ON"
    privileged: "yes"
    read_only: "y"
    stdin_open: "off"
    tty: "${WICK_BOOL_TEST:-YES}"
    oom_kill_disable: "n"
    depends_on: {db: {condition: service_started, restart: "ON", required: "no"}}
    pre_start: [{command: id, per_replica: "yes", privileged: "off"}]
    post_start: [{command: id, privileged: "on"}]
    pre_stop: [{command: id, privileged: "off"}]
    healthcheck: {disable: "yes"}
    volumes: [{type: volume, source: data, target: /data, read_only: "on"}]
  db:
    image: alpine
    healthcheck: {disable: "off"}
    build:
      context: .
      no_cache: "on"
      pull: "yes"
      privileged: "off"
networks: {default: {internal: "YES", attachable: "on"}}
volumes: {data: {external: "yes"}}
""",
    "typed-scalars": """name: typed
services: !!map
  api:
    image: alpine
    command: !!seq [echo, hi]
    environment:
      OCTAL: 0012
      HEXADECIMAL: !!int "0x10"
      BINARY: 0b101
      DECIMAL: 08
      SEPARATORS: 1_000
      UPPER: &enabled !!bool "True"
      COPY: *enabled
      NEGATIVE: -1.20
      SMALL: 1e-7
      LARGE: 1e7
      FRACTION: !!float "1.20"
      LITERAL: !!str 0012
      UNSET_SAMPLE: !!null "~"
""",
    "anchor-rebinding": """name: bindings
services:
  api: {&key image: &base alpine}
  worker: {*key : *base}
  db: {*key : &base redis}
  cache: {*key : *base}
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
    "service-patterns": """name: matches
services:
  web1: {image: nginx, depends_on: [db]}
  web2: {image: apache}
  web3: {image: dev, profiles: [dev]}
  db: {image: postgres}
""",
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
    "image-volumes": """name: demo
services:
  app:
    image: alpine
    volumes:
      - {type: image, source: "busybox:1", target: /tools, image: {subpath: bin}}
      - {type: image, source: alpine, target: /base, read_only: true}
""",
    "volume-drivers": """name: demo
services:
  app:
    image: alpine
    volumes: [remote:/remote, plugin:/plugin, files:/files, plain:/plain, numeric:/numeric, quoted:/quoted]
volumes:
  remote: {driver: local, driver_opts: {type: nfs, o: "addr=192.0.2.1,ro", device: ":/share"}}
  plugin: {driver: custom, driver_opts: {o: bind, device: ./unchanged, size: 16, weight: 1.5}}
  files: {driver: local, driver_opts: {o: bind, device: ./files}}
  plain: {driver: "", driver_opts: {}}
  numeric: {driver: local, driver_opts: {o: bind, device: 42}}
  quoted: {driver: local, driver_opts: {o: bind, device: "42"}}
""",
    "local-bind-volume": """name: demo
services:
  app:
    image: alpine
    volumes: [files:/app:ro, cache:/cache]
volumes:
  files: {driver: local, driver_opts: {type: none, o: bind, device: ./assets}}
  cache: {driver: local, driver_opts: {type: none, o: "bind,ro", device: /opt/cache}}
""",
    "volume-declarations": """name: demo
services:
  app:
    image: alpine
    volumes: ["db:/data", "shared:/shared:ro", "legacy:/old", "cache:/cache"]
volumes:
  db: {driver: local, name: demo-db, labels: [tier=db, flag]}
  shared: {external: true, name: common}
  legacy: {external: {name: older}}
  cache: {external: true}
""",
    "build-option-shapes": """name: demo
services:
  app:
    build:
      x-ci: {stage: test}
      additional_contexts: []
      extra_hosts: {}
      no_cache_filter: []
  worker:
    build:
      network: custom
      isolation: process
      additional_contexts: {assets: null, data: ""}
      no_cache_filter: ["one,two"]
""",
    "numeric-container-limits": """name: demo
services:
  app:
    image: alpine
    cpu_shares: 512.75
    cpu_period: 75001.25
    cpu_quota: 12345.9
    pids_limit: 32.5
    post_start: []
    pre_stop: []
    pre_start:
      - command: echo
        pids_limit: 4.75
  realtime: {image: alpine, cpu_rt_period: 50000.75, cpu_rt_runtime: 10000.25}
jobs:
  task: {image: alpine, cpu_shares: 50.5, triggers: {manual: true}}
""",
    "manual-jobs": """name: demo
services:
  web: {image: nginx}
jobs:
  task:
    image: alpine
    command: echo test
    triggers:
      manual: true
      schedule: ['0 0 * * *', {cron: '0 1 * * *', timezone: UTC, missed_fires: skip, concurrency: forbid}]
  other: {triggers: {manual: true}, profiles: [extra], image: hello-world}
  scheduled:
    extends: {service: task}
    triggers: {manual: false}
    image: busybox
""",
    "platform-security-config": """name: demo
services:
  api:
    image: alpine
    user: "0:0"
    group_add: ["0", root]
    security_opt: [label:disable, no-new-privileges=false, seccomp=unconfined, apparmor:unconfined]
    cap_add: [SYS_ADMIN, ALL]
    cap_drop: [SYS_PTRACE]
    userns_mode: private
    uts: host
    ipc: host
    pid: container:db
    isolation: process
    network_mode: bridge
    sysctls: {kernel.shmmax: 1234, net.ipv4.ip_forward: "1"}
    devices: ["/dev/dri:/dev/gpu:rw", "/dev/fuse"]
    device_cgroup_rules: ["c 226:* rmw"]
  other:
    image: alpine
    network_mode: host
    sysctls: ["net.ipv4.ip_forward=1", kernel.shmall]
""",
    "private-namespaces": """name: demo
services:
  api:
    image: alpine
    devices:
      - /dev/null
      - /dev/zero:/dev/zero:rwm
      - {source: /dev/tty, target: /dev/tty}
      - {source: /dev/urandom, target: /dev/urandom, permissions: rwm}
    device_cgroup_rules: ["c 1:3 rwm", "c 1:9 rwm"]
    cgroup: host
    userns_mode: host
    ipc: private
    uts: private
    privileged: false
    security_opt: ["no-new-privileges:true"]
    read_only: true
    cap_drop: [ALL]
  job: {image: alpine, security_opt: [no-new-privileges=true]}
  tool: {image: alpine, security_opt: [no-new-privileges]}
""",
    "service-metadata": """name: demo
services:
  web:
    image: alpine
    annotations: [flag, tier=old, tier=api, eq=a=b]
    ports:
      - {target: 80, published: 18000, name: web, app_protocol: http}
      - {target: 53, published: "18001", protocol: udp, mode: host, host_ip: 127.0.0.1}
  job:
    image: alpine
    annotations: {empty: null, enabled: true, count: 3}
""",
    "port-defaults": """name: demo
services:
  web:
    image: alpine
    ports:
      - {target: "0080", published: "18080", name: "", app_protocol: "", x-note: private}
      - {target: "+81", protocol: "", mode: ""}
      - {target: 65536}
      - {target: 0}
      - "82/"
""",
    "typed-publications": """name: demo
services:
  web:
    image: alpine
    ports:
      - {target: 80, published: 8000, name: old}
      - "8000:80"
      - {target: 80, published: 8000, name: new}
      - {target: 80, published: "8000", name: text}
      - "8000:80/udp"
""",
    "portable-ports": """name: demo
services:
  app:
    image: alpine
    ports:
      - "[::1]:8080:80"
      - "2001:db8::1:8800-8801:8000-8001/UDP"
      - "192.0.2.1::9000/SCTP"
      - {target: 9001, protocol: sctp, host_ip: "2001:db8::2", published: "8001"}
      - {target: 8002, protocol: custom, mode: custom}
    expose: ["9000-9001/sctp", "80/SCTP"]
""",
    "private-ports": """name: demo
services:
  db: {image: mariadb, expose: [3306, 33060, "53/udp", "8000-8002/tcp", 3306]}
  web: {image: wordpress, expose: []}
""",
    "dynamic-ports": """name: demo
services:
  web:
    image: alpine
    scale: 2
    ports: [80, "0:81", "127.0.0.1::53/udp", "127.0.0.1:18080-18090:8080", {target: 443, host_ip: 127.0.0.1}]
  proxy:
    image: alpine
    ports: ["127.0.0.1:18100-18102:100-102/udp", "3000-3001", {target: 5000, published: "18500-18503"}]
""",
    "port-range-order": """name: demo
services:
  web:
    image: alpine
    volumes:
      - {type: bind, source: ./local, target: /local, bind: {propagation: rprivate, x-meta: yes}}
      - {type: bind, source: ./cache, target: /cache, bind: {create_host_path: false}}
      - {type: volume, target: /data, volume: {x-meta: yes}, x-extra: 1}
    ports: ["+9300-+9303:98-101", "00:443", "0-1:200-201/udp", "0-2:300"]
  db:
    image: alpine
    ports: ["8-12", {target: 5000, published: 12345}]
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
    domainname: internal.test
    dns: ["", 192.0.2.53, "2001:db8::1", 192.0.2.54, 192.0.2.55, 192.0.2.53]
    dns_search: example.test
    dns_opt: ["ndots:1", "timeout:2", rotate, rotate]
    tmpfs: /tmp
    read_only: true
    ports: ["18003:8080", "18003:8080/udp"]
""",
    "dependency-options": """name: demo
services:
  api:
    image: alpine
    depends_on:
      db: {condition: service_started, restart: true}
      cache: {condition: service_healthy, required: false}
  db: {image: alpine}
  cache: {image: alpine, profiles: [cache]}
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
    depends_on: {db: {condition: service_healthy, x-readiness: {team: local}}}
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
    "env-file-formats": """name: demo
services:
  api:
    image: alpine
    env_file:
      - {path: first.env, format: .env}
      - {path: optional.env, required: false, format: custom}
      - {path: second.env, format: ""}
    pre_start:
      - command: echo
        env_file: [{path: first.env, format: .env}]
  empty: {image: alpine, env_file: []}
  missing: {image: alpine, env_file: [{path: "", required: false}]}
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
      extra_hosts: ["mirror=192.0.2.20,[::1],192.0.2.10", gateway=host-gateway]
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
  words:
    image: alpine
    entrypoint: >-
      echo before; ignored
    command: >-
      printf a\tb c\nd `echo a b` $$(echo "two words") \| 12>file
    post_start:
      - command: echo hook && ignored
    pre_stop:
      - command: echo "2">file
""",
    "shared-mounts": """name: demo
services:
  backup:
    image: alpine
    volumes_from: [web:ro, container:legacy:ro, container:cache]
  web:
    image: alpine
    volumes_from: [db:rw]
    volumes: [./public:/public:ro]
  db:
    image: alpine
    scale: 2
    volumes: [data:/data, /cache]
volumes:
  data: {}
""",
    "service-hooks": """name: demo
services:
  web:
    image: alpine
    post_start:
      - command: echo ready
        user: "1000"
        working_dir: /tmp
        environment: [FOO=bar]
        privileged: false
    pre_stop:
      - command: [echo, goodbye]
""",
    "remote-build": """name: demo
services:
  web:
    build:
      context: https://example.invalid/repo.git#main:src
      dockerfile: docker/App
      additional_contexts: [assets=https://example.invalid/assets.tar.gz, base=docker-image://alpine:3]
  api:
    build: git@example.invalid:demo/repo.git
""",
    "init-containers": """name: demo
services:
  api:
    image: alpine
    environment: {ROLE: server, LOG: info}
    volumes: [data:/data]
    depends_on: [seed]
    pre_start:
      - command: echo prepare
        environment: {ROLE: init}
        volumes_from: [seed:ro]
        pid: service:seed
      - ipc: service:seed
        command: echo shared
      - network_mode: service:seed
        command: echo network
      - image: busybox
        command: [echo, check]
        per_replica: true
  seed:
    image: alpine
    ipc: shareable
    volumes: [data:/seed]
volumes: {data: {}}
""",
    "mount-options": """name: demo
services:
  api:
    image: alpine
    shm_size: 64m
    volumes:
      - {type: tmpfs, target: /tmp, tmpfs: {size: 16m, mode: 01777}}
      - {type: bind, source: ./src, target: /app, consistency: cached, bind: {propagation: private, recursive: enabled, selinux: z}}
      - {type: volume, target: /scratch, x-extra: true, volume: {x-note: 1, labels: [tier=cache, discard], nocopy: true}}
      - {type: volume, source: data, target: /logs, read_only: true, volume: {subpath: app/logs, nocopy: true}}
      - "data:/cache:rw,ro,nocopy"
      - "data:/write:ro,nocopy,rw"
      - "./shared:/shared:rw,private,ro,rshared"
      - "./slave:/slave:slave,z"
      - {type: bind, source: ./input, target: /input, bind: {propagation: rslave}}
      - {type: bind, source: ./output, target: /output, bind: {propagation: shared}}
      - "./path:/path:ro,rprivate,Z"
      - "./other:/other:private,z"
volumes: {data: {}}
networks: {default: {labels: [tier=private, bare]}}
""",
    "file-configs": """name: demo
services:
  web:
    image: alpine
    configs:
      - settings
      - {source: embedded, mode: 420, uid: "1000", gid: "1001"}
      - source: fromenv
        mode: "440"
        target: /etc/values
      - source: other
        mode: 0
        target: /etc/other.ini
configs:
  embedded:
    content: |
      data=one
      more=two
  fromenv: {environment: WICK_TEST_CONFIG}
  settings: {file: ./settings.ini, labels: {tier: 42}}
  other: {name: named, file: other.ini}
  unused: {file: unused.ini}
""",
    "runtime-secrets": """name: demo
services:
  api:
    image: alpine
    secrets:
      - config
      - source: credential
        target: token
        mode: "400"
        uid: "65534"
        gid: "65534"
  worker: {image: alpine}
secrets:
  config: {file: ../private/config}
  credential: {environment: WICK_TEST_SECRET, labels: [scope=local, private]}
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
      no_cache_filter: test
      cache_from: [demo:cache, "type=local,src=./cache,tag=dev", "type=gha,scope=app"]
      cache_to: [type=inline, "type=registry,ref=demo:cache", "type=local,dest=./cache,tag=dev"]
      extra_hosts: {buildhost: [192.0.2.20, 192.0.2.10, "::1"]}
      shm_size: 64m
      ulimits: {nofile: {soft: 1000, hard: 2000}, nproc: 100, core: 0, fsize: {soft: 0, hard: 20}}
      network: none
      isolation: default
      privileged: false
      entitlements: []
    isolation: default
    platform: linux/arm64
    image: demo/api:dev
    pull_policy: build
    depends_on: [base]
  base: {build: {context: ./base, network: default}}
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
    cpuset: "0"
    oom_score_adj: 250
    oom_kill_disable: false
    mem_swappiness: 0
    memswap_limit: 2G
    mem_limit: 1.5G
    mem_reservation: 256MiB
    cpu_shares: 512
    cpus: "0.5"
    pids_limit: 64
    cgroup_parent: /ci/build
  worker:
    image: alpine
    memswap_limit: -1
    mem_limit: 256MiB
    cpus: "0.25"
    pids_limit: 32
    cgroup: private
    cgroup_parent: ci/build
    oom_score_adj: -1000
    oom_kill_disable: true
    mem_swappiness: 50
  bandwidth:
    image: alpine
    cpu_period: 50000
    cpu_quota: 150001
    cpuset: "0-2,5"
  defaults: {image: alpine, cpus: 0, cpu_quota: 0, cpu_period: 0, mem_limit: 0, mem_reservation: 0, memswap_limit: 0, pids_limit: 0}
  fractional:
    image: alpine
    cpus: "0.333333333"
    cpuset: "0-0,0"
  quota:
    image: alpine
    cpu_period: "75001"
    cpu_quota: 12345
    cpu_rt_period: "1000000"
    cpu_rt_runtime: 950000
  unlimited:
    image: alpine
    cpu_quota: -1
    cpu_period: 0
    cpu_rt_period: 0
    cpu_rt_runtime: "0"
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
    "build-platform-mismatch": "name: demo\nservices: {a: {platform: linux/arm64, build: {context: ., platforms: [linux/amd64]}}}",
    "fractional-memory-byte": "name: demo\nservices: {a: {image: alpine, mem_limit: 1.5b}}",
    "fractional-shm-byte": 'name: demo\nservices: {a: {build: {context: ., shm_size: "0.5"}}}',
    "overflow-tmpfs-size": "name: demo\nservices: {a: {image: alpine, volumes: [{type: tmpfs, target: /cache, tmpfs: {size: 8192p}}]}}",
    "string-build-limit": 'name: demo\nservices: {a: {build: {context: ., ulimits: {nofile: "100"}}}}',
    "float-build-limit": "name: demo\nservices: {a: {build: {context: ., ulimits: {nofile: 2.0}}}}",
    "duplicate-build-stage": "services: {app: {build: {no_cache_filter: [base, base]}}}",
    "duplicate-build-host": "services: {app: {build: {extra_hosts: [a=127.0.0.1, a=127.0.0.1]}}}",
    "numeric-build-host": "services: {app: {build: {extra_hosts: {mirror: 42}}}}",
    "invalid-log-option": "name: demo\nservices: {a: {image: alpine, logging: {options: {compress: true}}}}",
    "invalid-storage-option": "name: demo\nservices: {a: {image: alpine, storage_opt: {size: [10G]}}}",
    "numeric-tty": "services: {app: {image: alpine, tty: 1}}",
    "numeric-string-init": "services: {app: {image: alpine, init: '0'}}",
    "quoted-healthcheck-fraction": "services: {app: {image: alpine, healthcheck: {retries: '1.9'}}}",
    "bad-healthcheck-retries": "services: {app: {image: alpine, healthcheck: {retries: -1}}}",
    "disabled-bad-test": "services: {app: {image: alpine, healthcheck: {disable: true, test: [UNKNOWN]}}}",
    "restart-boolean": "services: {app: {image: alpine, restart: false}}",
    "bad-healthcheck-boolean": "services: {app: {image: alpine, healthcheck: {disable: maybe}}}",
    "numeric-command-arg": "x-time: &time 10\nservices: {app: {image: alpine, command: [sleep, *time]}}",
    "boolean-entrypoint": "services: {app: {image: alpine, entrypoint: [true]}}",
    "numeric-profile": "services: {app: {image: alpine, profiles: [123]}}",
    "numeric-label-list": "services: {app: {image: alpine, labels: [123]}}",
    "boolean-environment-list": "services: {app: {image: alpine, environment: [true]}}",
    "boolean-group": "services: {app: {image: alpine, group_add: [true]}}",
    "cleaned-target-conflict": "services: {app: {image: alpine, volumes: [{type: volume, target: /cache/./}, /cache]}}",
    "numeric-dns-search": "services: {app: {image: alpine, dns_search: [123]}}",
    "numeric-healthcheck-arg": "services: {app: {image: alpine, healthcheck: {test: [CMD, echo, 1]}}}",
    "numeric-build-tag": "services: {app: {build: {context: ., tags: [123]}}}",
    "boolean-hook-arg": "services: {app: {image: alpine, post_start: [{command: [echo, false]}]}}",
    "numeric-image-alias": "x-img: &img 123\nservices: {app: {image: *img}}",
    "boolean-hostname": "services: {app: {image: alpine, hostname: true}}",
    "numeric-cpuset": "services: {app: {image: alpine, cpuset: 0}}",
    "numeric-build-target": "services: {app: {build: {context: ., target: 123}}}",
    "boolean-config-content": "services: {app: {image: alpine}}\nconfigs: {data: {content: false}}",
    "numeric-volume-name": "services: {app: {image: alpine}}\nvolumes: {data: {name: 123}}",
    "numeric-hook-user": "services: {app: {image: alpine, post_start: [{command: id, user: 1000}]}}",
    "numeric-init-image": "services: {app: {image: alpine, pre_start: [{command: id, image: 123}]}}",
    "boolean-port-name": "services: {app: {image: alpine, ports: [{target: 80, name: true}]}}",
    "numeric-grant-source": "services: {app: {image: alpine, configs: [{source: 123}]}}\nconfigs: {'123': {content: text}}",
    "network-driver-bool": "name: demo\nservices: {app: {image: alpine}}\nnetworks: {default: {driver_opts: {opt: true}}}",
    "ipam-subnet-number": "name: demo\nservices: {app: {image: alpine}}\nnetworks: {default: {ipam: {config: [{subnet: 123}]}}}",
    "ipam-aux-number": "name: demo\nservices: {app: {image: alpine}}\nnetworks: {default: {ipam: {config: [{aux_addresses: {host: 123}}]}}}",
    "ipam-options-number": "name: demo\nservices: {app: {image: alpine}}\nnetworks: {default: {ipam: {options: {count: 2}}}}",
    "quoted-network-priority": 'services: {app: {image: alpine, networks: {default: {priority: "2"}}}}',
    "numeric-network-alias": "services: {app: {image: alpine, networks: {default: {aliases: [1]}}}}",
    "boolean-interface-name": "services: {app: {image: alpine, networks: {default: {interface_name: false}}}}",
    "hook-quoted-gateway-priority": 'services: {app: {image: alpine, pre_start: [{command: echo, networks: {default: {gw_priority: "1"}}}]}}',
    "link-local-scalar": "name: demo\nservices: {app: {image: alpine, networks: {default: {link_local_ips: 169.254.1.2}}}}",
    "provider-required-type": "name: demo\nservices: {db: {provider: {options: {region: west}}}}",
    "provider-nested-option": "name: demo\nservices: {db: {provider: {type: example, options: {foo: {nested: 1}}}}}",
    "realtime-duration": "name: demo\nservices: {app: {image: alpine, cpu_rt_period: 1s}}",
    "realtime-overflow": "name: demo\nservices: {app: {image: alpine, cpu_rt_runtime: '9223372036854775808'}}",
    "numeric-external-name": "services: {app: {image: alpine}}\nnetworks: {default: {external: {name: 42}}}",
    "conflicting-volume-name": "services: {app: {image: alpine, volumes: [data:/data]}}\nvolumes: {data: {name: other, external: {name: shared}}}",
    "duplicate-secret-name": "name: demo\nservices: {app: {image: alpine, secrets: [key]}}\nsecrets: {key: {external: {name: foo}, name: bar}}",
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
    "invalid-annotations": "name: demo\nservices: {api: {image: alpine, annotations: {key: [nested]}}}",
    "empty-bind-address": "name: demo\nservices: {app: {image: alpine, ports: [{target: 80, host_ip: ''}]}}",
    "invalid-target-range": "name: demo\nservices: {app: {image: alpine, ports: [{target: '80-82'}]}}",
    "boolean-publication": "name: demo\nservices: {app: {image: alpine, ports: [{target: 80, published: true}]}}",
    "fractional-publication": "name: demo\nservices: {app: {image: alpine, ports: [{target: 80, published: 8.5}]}}",
    "invalid-short-bind": "name: demo\nservices: {app: {image: alpine, ports: ['[not-an-ip]:8080:80']}}",
    "invalid-long-bind": "name: demo\nservices: {app: {image: alpine, ports: [{target: 80, host_ip: '[::1]'}]}}",
    "invalid-short-protocol": "name: demo\nservices: {app: {image: alpine, ports: ['80/custom']}}",
    "invalid-port-field": "name: demo\nservices: {api: {image: alpine, ports: [{target: 80, published: 8080, typo: x}]}}",
    "invalid-labels": "name: demo\nservices: {api: {image: alpine, labels: {key: [nested]}}}",
    "invalid-explicit-bool": "services: {app: {image: alpine, environment: {A: !!bool maybe}}}",
    "invalid-explicit-int": "services: {app: {image: alpine, environment: {A: !!int 1.25}}}",
    "alias-undefined": "services: {app: *unknown}",
    "alias-recursive": "services: {app: &app {<<: *app, image: alpine}}",
    "alias-nonmapping": "services: {app: {<<: [one, two], image: alpine}}",
    "profile-type": "name: demo\nservices: {app: {image: alpine, profiles: dev}}",
    "profile-dependency": "name: demo\nservices: {app: {image: alpine, depends_on: [db]}, db: {image: alpine, profiles: [dev]}}",
    "required-variable": 'services: {api: {image: "${WICK_TEST_MISSING:?required}"}}',
    "bad-interpolation": 'services: {api: {image: "${WICK_TEST_MISSING"}}',
    "missing-env": "services: {api: {image: alpine, env_file: absent.env}}",
    "unknown-env-format": "services: {api: {image: alpine, env_file: [{path: first.env, format: custom}]}}",
    "numeric-env-path": "services: {api: {image: alpine, env_file: [{path: 42, required: false}]}}",
    "raw-key-space": "services: {api: {image: alpine, env_file: [{path: spaced.env, format: raw}]}}",
    "malformed-env": "services: {api: {image: alpine, env_file: bad.env}}",
    "unclosed-substitution": "services: {api: {image: alpine, command: 'echo $$(unfinished'}}",
    "bare-parenthesis": "services: {api: {image: alpine, entrypoint: 'echo )'}}",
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
    "volume-driver-bool": "name: demo\nservices: {app: {image: alpine, volumes: [data:/data]}}\nvolumes: {data: {driver_opts: {flag: true}}}",
    "external-volume-driver": "name: demo\nservices: {app: {image: alpine, volumes: [db:/data]}}\nvolumes: {db: {external: true, driver: local}}",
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
    annotations: [tier=old, keep]
    attach: true
    dns: 192.0.2.53
    dns_search: example.test
    tmpfs: ["/tmp:size=1m", /run]
    ulimits: {core: 0, nofile: {soft: 512, hard: 1024}}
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
    annotations: {tier: api}
    environment: {A: local, B: added}
    dns: ["", 192.0.2.54, 192.0.2.53]
    dns_search: [example.test, svc.test]
    tmpfs: "/tmp:size=2m"
    ulimits: {core: {soft: 0, hard: 10}, nofile: 2048}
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

    def check(*files, invalid=False, options=()):
        args = [*files, "config", *options, "--format", "json"]
        outputs = [invoke(cli, args, cwd, invalid) for cli in (docker, wick)]
        if invalid:
            return
        left, right = [json.dumps(json.loads(s), sort_keys=True, indent=2) for s in outputs]
        if left != right:
            diff = difflib.unified_diff(left.splitlines(), right.splitlines(), "docker", "wick")
            raise AssertionError(f"{args}\n" + "\n".join(diff))

    # compose-go override/merge.go applies logging and per-limit rules before
    # the ordinary null fallback. A later file cannot hide an invalid base.
    limits = "logging: {driver: local, options: {max-file: '2'}}, ulimits: {nofile: 42}"
    for initial, override, invalid in [
        (limits, "logging: null", True),
        (limits, "logging: {driver: null}", True),
        (limits, "ulimits: {nofile: null}", True),
        ("logging: null", limits, True),
        ("ulimits: {nofile: null}", limits, True),
        (limits, "logging: {driver: !reset null}, ulimits: {nofile: !reset null}", False),
        (limits, "logging: {driver: none}, ulimits: {nofile: {soft: 12, hard: 24}}", False),
        (limits, "logging: {options: {max-file: null}}, ulimits: null", False),
    ]:
        for filename, fields in [("runtime.yml", initial), ("later.yml", override)]:
            (other / filename).write_text("services: {web: {image: alpine, " + fields + "}}")
        check("-f", "local/runtime.yml", "-f", "local/later.yml", invalid=invalid)

    (cwd / "binding.env").write_text('MODE="expanded" # standard parser only\n')
    for initial, override in [
        ("[binding.env, {path: binding.env, format: raw}]", "binding.env"),
        ("binding.env", "[{path: binding.env, format: raw}, binding.env]"),
        ("[{path: binding.env, format: raw}]", "[binding.env, {path: binding.env, format: raw}]"),
        ("[{path: binding.env, required: true}]", "[{path: binding.env, format: raw}, {path: binding.env, required: true}]"),
    ]:
        for filename, files in [("base-env.yml", initial), ("next-env.yml", override)]:
            (cwd / filename).write_text("services: {web: {image: alpine, env_file: " + files + "}}")
        for flags in [(), ("--no-env-resolution",), ("--no-interpolate",)]:
            check("-f", "base-env.yml", "-f", "next-env.yml", options=flags)

    (other / "probe.yml").write_text("""services:
  web: {image: alpine, healthcheck: {test: [CMD, echo], interval: 2s, retries: 4}}
""")
    for fields in ["disable: true", "test: [], retries: 0", "test: [NONE]"]:
        (other / "probe-local.yml").write_text("services: {web: {healthcheck: {" + fields + "}}}")
        check("-f", "local/probe.yml", "-f", "local/probe-local.yml")

    (other / "bindings.yml").write_text("""services:
  app:
    image: alpine
    ports: [{target: 80, published: 8000, name: first}, "8001:81", "8000:80/udp", "9300-9303:98-101"]
""")
    (other / "published.yml").write_text("""services:
  app:
    ports:
      - {target: 80, published: "8000", name: quoted}
      - {target: 81, published: 8001}
      - {target: 80, published: 8000, name: replaced}
      - {target: 99, published: "9301", name: inside-range}
""")
    for flags in [(), ("--no-interpolate",), ("--no-normalize",)]:
        check("-f", "local/bindings.yml", "-f", "local/published.yml", options=flags)

    (other / "pools.yml").write_text("""name: pools
services: {app: {image: alpine}}
networks:
  default:
    ipam:
      config: [{subnet: 172.25.0.0/24, gateway: 172.25.0.9}]
""")
    (other / "more-pools.yml").write_text("""networks:
  default:
    ipam:
      config:
        - {subnet: 172.24.0.0/24}
        - {subnet: 172.25.0.0/24, ip_range: 172.25.0.64/26}
        - {subnet: 172.26.0.0/24}
""")
    check("-f", "local/pools.yml", "-f", "local/more-pools.yml")

    # compose-go v2.17.0 override/merge.go converts scalar overrides
    # only where the previous document already supplies a collection.
    (other / "collections.yml").write_text("""name: collections
services:
  web:
    image: alpine
    build:
      args: [A=base, KEEP=yes]
      labels: {version: old}
      additional_contexts: [one=./one]
      extra_hosts: {db: 192.0.2.1, mirror: ["[::1]", 192.0.2.5]}
    environment: {A: base, KEEP: yes}
    labels: [team=dev]
    annotations: {owner: dev}
    sysctls: [net.core.somaxconn=128]
    dns_opt: [rotate]
    dns: 192.0.2.52
    dns_search: local.test
    tmpfs: /tmp
    extra_hosts: [db=192.0.2.1]
    volumes: [data:/data]
volumes: {data: {labels: {team: dev}}}
""")
    (other / "mapping.yml").write_text("""services:
  web:
    environment: {MODE: [release, debug], A: replaced}
    labels: {"team=ops": east}
    annotations: {tier: [web, app]}
    dns_opt: {"timeout:2": null, "ndots:1": null}
    dns: {"192.0.2.53": null}
    dns_search: {example.test: null}
    tmpfs: {/cache: null}
""")
    # compose-go v2.17.0 override/merge.go keeps quoted shorthand
    # distinct from non-string scalars, including values from anchors.
    (other / "typed.yml").write_text("""services:
  web:
    build:
      args: false
      additional_contexts: 12
      labels: 3.5
      extra_hosts: false
    environment: &disabled false
    labels: 12
    annotations: *disabled
    sysctls: 3.5
    dns_opt: *disabled
    dns_search: 5
    dns: false
    extra_hosts: 0
    tmpfs: false
volumes: {data: {labels: false}}
""")
    (other / "quoted.yml").write_text("""services:
  web:
    environment: 'false'
    labels: "12"
    annotations: "false"
    dns_search: '5'
    dns_opt: 'false'
""")
    for filename in ("typed.yml", "quoted.yml"):
        files = ["-f", "local/collections.yml", "-f", "local/" + filename]
        for flags in ([], ["--no-interpolate"], ["--no-normalize"], ["--no-env-resolution"]):
            check(*files, options=flags)
    check("-f", "local/typed.yml", "-f", "local/collections.yml", invalid=True)
    (other / "empty-build.yml").write_text("services: {web: {build: []}}")
    check("-f", "local/collections.yml", "-f", "local/empty-build.yml")
    mapping = ["-f", "local/collections.yml", "-f", "local/mapping.yml"]
    for flags in ([], ["--no-interpolate"], ["--no-normalize"], ["--no-env-resolution"]):
        check(*mapping, options=flags)
    check("-f", "local/mapping.yml", "-f", "local/collections.yml", invalid=True)
    (other / "scalars.yml").write_text("""services:
  web:
    build:
      args: A=override
      labels: stage=test
      additional_contexts: two=./two
      extra_hosts: db=192.0.2.2
    environment: A=override=tail
    labels: team=ops
    annotations: extra=value
    sysctls: net.core.somaxconn=256
    dns_opt: timeout:2
    extra_hosts: db:192.0.2.1
volumes: {data: {labels: team=ops}}
""")
    layered = ["-f", "local/collections.yml", "-f", "local/scalars.yml"]
    check(*layered)
    for option in ("--no-interpolate", "--no-normalize", "--no-path-resolution",
                   "--no-env-resolution", "--no-consistency"):
        check(*layered, options=[option])
    hashes = [invoke(cli, [*layered, "config", "--hash", "*"], cwd) for cli in (docker, wick)]
    if hashes[0] != hashes[1]:
        raise AssertionError(hashes)
    check("-f", "local/scalars.yml", "-f", "local/collections.yml", invalid=True)

    (other / "compose.yaml").write_text("""services:
  web: {image: "alpine:${TAG}", volumes: ["./data:/data:ro"]}
""")
    (other / "compose.override.yaml").write_text("services: {web: {command: echo}}")
    (other / ".env").write_text("TAG=project")
    (cwd / "override.env").write_text("TAG=explicit")
    for flag in ("--project-directory", "--workdir"):
        check(flag, "local")
        check(flag, "local", "--env-file", "override.env", "-f", "local/compose.yaml")
    (other / "unused.yml").write_text("""networks: {spare: {driver: bridge}}
volumes: {unused: {labels: {tier: cold}}}
secrets: {token: {file: ./never-opened}}
""")
    for flag in ("--all-resources", "--all-resources=false"):
        check(flag, "--ansi=never", "-f", "local/compose.yaml", "-f", "local/unused.yml")
    check("--ansi=always", "--no-ansi", invalid=True)
    check("--project-directory", "local", "--workdir", ".", invalid=True)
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
    (other / "process.yml").write_text("""name: layered
services:
  db: {image: alpine}
  app:
    image: alpine
    depends_on: {db: {condition: service_healthy, required: false, restart: true}}
    group_add: ["1001", "1002"]
    cap_add: [NET_BIND_SERVICE, NET_BIND_SERVICE]
    cap_drop: []
    security_opt: [no-new-privileges]
    post_start:
      - {command: [echo, once], environment: {A: a, B: b}}
    device_cgroup_rules: ["c 1:3 rwm"]
    volumes_from: [db]
""")
    (other / "process-dev.yml").write_text("""services:
  app:
    depends_on: [db]
    group_add: ["1002", "1003"]
    security_opt: [no-new-privileges, "no-new-privileges:true"]
    post_start:
      - {environment: {B: b, A: a}, command: [echo, once]}
      - {command: [echo, twice]}
    device_cgroup_rules: ["c 1:3 rwm"]
    volumes_from: [db]
""")
    for flags in ([], ["--no-interpolate"], ["--no-normalize"], ["--no-normalize", "--no-interpolate"]):
        args = ["-f", "local/process.yml", "-f", "local/process-dev.yml", "config", "--format=json", *flags]
        assert json.loads(invoke(docker, args, cwd)) == json.loads(invoke(wick, args, cwd)), args
    for field, value in (("group_add", "staff"), ("security_opt", "no-new-privileges"),
                         ("volumes_from", "db"), ("extra_hosts", "dev=127.0.0.1")):
        (other / "duplicates.yml").write_text(f"services: {{app: {{image: alpine, {field}: [{value}, {value}]}}, db: {{image: alpine}}}}")
        check("-f", "local/duplicates.yml", invalid=True)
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
    # A conflicting root file makes a wrong base observable even when both exist.
    for folder, value in ((cwd, "root"), (library, "library")):
        (folder / "hook.env").write_text(f"HOOK={value}\n")
        (folder / "hook.labels").write_text(f"origin={value}\n")
    (library / "hook.yml").write_text("""services:
  app:
    image: alpine
    build: {dockerfile: Dockerfile}
    x-develop: {watch: [{action: rebuild, path: ./src}]}
    pre_start:
      - command: echo
        env_file: hook.env
        label_file: hook.labels
        volumes: [./input:/input:ro, {type: bind, source: ./output, target: /output}]
""")
    for entry in ("include: [library/hook.yml]",
                  "services: {app: {extends: {file: library/hook.yml, service: app}}}"):
        base.write_text(entry)
        for flags in ([], ["--no-path-resolution"], ["--no-interpolate"],
                      ["--no-interpolate", "--no-path-resolution"]):
            check(config_flags=flags)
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
---
services:
  cache:
    environment: [WICK_TEST_NESTED, LOCAL=$WICK_TEST_LOCAL]
    volumes: ["./src:/src:ro"]
""")
    (lib / "base.yml").write_text("services: {common: {image: alpine}}\n---\nservices: {common: {label_file: tags}}")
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
    dns: "${WICK_TEST_DNS:-192.0.2.53}"
    tmpfs: ["/tmp:size=1m", "/tmp:size=2m"]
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

    project.write_text("""name: demo
services:
  app: {image: alpine, volumes: [data:/data], secrets: [key], configs: [settings]}
networks:
  default: {labels: [a=first, b=other, a=last], internal: "${INTERNAL:-true}"}
volumes:
  data: {labels: [a=first, a=last], driver_opts: {size: 10}}
configs:
  settings: {content: "hello", x-stage: {active: true}}
secrets:
  key: {external: true, x-note: example}
""")
    for extra in ([], ["--no-normalize"]):
        args = [*flags, *extra]
        reference = json.loads(invoke(docker, args, cwd))
        assert reference["networks"]["default"]["labels"] == ["a=last", "b=other"]
        assert json.loads(invoke(wick, args, cwd)) == reference
    project.write_text("""services:
  db:
    image: alpine
    healthcheck: {test: [CMD, "true"], interval: "${INTERVAL:-5s}", x-note: example}
  api:
    image: alpine
    depends_on: {db: {condition: service_healthy, restart: "${RESTART:-true}", x-note: example}}
  web: {image: alpine, depends_on: [api]}
""")
    for extra in ([], ["--no-normalize"]):
        args = [*flags, *extra]
        reference = json.loads(invoke(docker, args, cwd))
        assert json.loads(invoke(wick, args, cwd)) == reference

    project.write_text("name: declared\n" + project.read_text())
    for extra, name in (([], "override"), (["--no-normalize"], "declared")):
        args = ["-p", "override", *flags, *extra]
        reference = json.loads(invoke(docker, args, cwd))
        assert reference["name"] == name
        assert json.loads(invoke(wick, args, cwd)) == reference

    project.write_text("""services:
  app:
    image: alpine
    volumes:
      - {type: bind, source: ./local, target: /local, bind: {propagation: rprivate, x-meta: yes}}
      - {type: bind, source: ./cache, target: /cache, bind: {create_host_path: false}}
      - {type: volume, target: /data, volume: {x-meta: yes}, x-extra: 1}
    ports: ["+9300-+9303:98-101", "00:443", {target: 80, published: 1.0}, {target: 300, published: 12345}]
""")
    assert json.loads(invoke(wick, flags, cwd)) == json.loads(invoke(docker, flags, cwd))

    for case, section in {
        "config-option": "services: {app: {image: alpine, configs: [{source: a, unknown: true}]}}",
        "secret-mode": "services: {app: {image: alpine, secrets: [{source: a, mode: []}]}}",
        "build-secret-gid": "services: {app: {build: {secrets: [{source: a, gid: []}]}}}",
        "mount-unknown": "services: {app: {image: alpine, volumes: [{target: /app, type: volume, typo: 1}]}}",
        "mount-bind": "services: {app: {image: alpine, volumes: [{target: /app, type: bind, bind: {recursive: invalid}}]}}",
        "mount-tmpfs": "services: {app: {image: alpine, volumes: [{target: /app, type: tmpfs, tmpfs: {size: []}}]}}",
        "mount-volume": "services: {app: {image: alpine, volumes: [{target: /app, type: volume, volume: {nocopy: []}}]}}",
        "mount-image": "services: {app: {image: alpine, volumes: [{target: /app, type: image, image: {subpath: true}}]}}",
        "port-missing-target": "services: {app: {image: alpine, ports: [{published: 80}]}}",
        "port-host-ip": "services: {app: {image: alpine, ports: [{target: 80, host_ip: bad}]}}",
        "port-unknown": "services: {app: {image: alpine, ports: [{target: 80, unexpected: 2}]}}",
        "port-fraction": "services: {app: {image: alpine, ports: [{target: 80, published: 1.5}]}}",
        "port-zero": "services: {app: {image: alpine, ports: ['8000:0']}}",
        "health-interval": "services: {app: {image: alpine, healthcheck: {interval: []}}}",
        "health-retries": "jobs: {task: {image: alpine, healthcheck: {retries: true}, triggers: {manual: true}}}",
        "health-field": "services: {app: {image: alpine, healthcheck: {unexpected: 2}}}",
        "dependency-condition": "services: {app: {image: alpine, depends_on: {db: {required: false}}}, db: {image: alpine}}",
        "dependency-invalid": "services: {app: {image: alpine, depends_on: {db: {condition: bad}}}, db: {image: alpine}}",
        "dependency-duplicate": "services: {app: {image: alpine, depends_on: [db, db]}, db: {image: alpine}}",
        "dependency-restart": "services: {app: {image: alpine, depends_on: {db: {condition: service_started, restart: 1}}}, db: {image: alpine}}",
        "build-cache": "services: {app: {build: {cache_to: [{}]}}}",
        "build-pull": "services: {app: {build: {pull: 1}}}",
        "build-unknown": "services: {app: {build: {unrecognized: true}}}",
        "build-host": "services: {app: {build: {extra_hosts: {mirror: false}}}}",
        "fractional-memory": "services: {app: {image: alpine, mem_limit: 1.5}}",
        "job-cpu": "jobs: {task: {image: alpine, cpu_shares: true, triggers: {manual: true}}}",
        "hook-list": "services: {app: {image: alpine, pre_start: [{command: echo, group_add: {}}]}}",
        "hook-command": "services: {app: {image: alpine, post_start: [{command: [{}]}]}}",
        "hook-missing-command": "services: {app: {image: alpine, pre_stop: [{}]}}",
        "security-options": "services: {app: {image: alpine, security_opt: true}}",
    }.items():
        project.write_text(section)
        for cli in (docker, wick):
            invoke(cli, flags, cwd, invalid=True)
        evidence["rejected"].append(f"config-no-interpolate-{case}")

    for kind, setting in (("networks", "internal: 1"), ("volumes", "driver_opts: [bad]"),
                          ("secrets", "labels: {key: [value]}"), ("configs", "driver: invalid"),
                          ("volumes", "name: {}"), ("networks", "labels: {'': empty}")):
        project.write_text(f"services: {{app: {{image: alpine}}}}\n{kind}: {{sample: {{{setting}}}}}\n")
        for cli in (docker, wick):
            invoke(cli, flags, cwd, invalid=True)
        evidence["rejected"].append(f"config-no-interpolate-{kind}-{setting.split(':')[0]}")

    project.write_text("""name: demo
services:
  app:
    image: alpine
    environment: {A: parent, C: 123}
    command: [echo, parent]
    read_only: true
    build: .
    pull_policy: if_not_present
    links: [db:sql]
    pid: service:helper
    volumes_from: [data:ro, container:remote]
    volumes: ["data:/parent/./cache/../"]
    pre_start:
      - command: echo prepare
        environment: {A: override, B: "$WICK_TEST_SHELL"}
        networks: [back]
        volumes: ["data:/init"]
      - image: busybox
        per_replica: false
  db: {image: postgres}
  helper: {image: alpine}
  data: {image: busybox}
networks: {back: {}}
volumes: {data: {}}
""")
    for extra in ([], ["--no-normalize"], ["--no-normalize=false"]):
        args = [*flags, *extra]
        actual = json.loads(invoke(wick, args, cwd))
        reference = json.loads(invoke(docker, args, cwd))
        assert actual == reference, (args, actual, reference)
        hooks = actual["services"]["app"]["pre_start"]
        assert "volumes" not in hooks[1]
        assert ("image" in hooks[0]) == ("--no-normalize" not in extra)

    project.write_text(CASES["build-pairs"] + """  named:
    image: alpine
    build: {args: {COMPOSE_PROJECT_NAME: null, WICK_TEST_SHELL: null}}
    environment: [COMPOSE_PROJECT_NAME, WICK_TEST_SHELL]
  namedlist:
    image: alpine
    build: {args: [COMPOSE_PROJECT_NAME, WICK_TEST_SHELL]}
    environment: {COMPOSE_PROJECT_NAME: null, WICK_TEST_SHELL: null}
  raw:
    image: alpine
    build: {args: [A=old, A, WICK_TEST_SHELL]}
    environment: [A=old, A, WICK_TEST_SHELL, B=literal, B=$WICK_TEST_SHELL]
    labels: [role=old, role=api]
    annotations: [owner=old, owner=dev]
    sysctls: [net.core.somaxconn=127, net.core.somaxconn=256]
    expose: [80, "80", 81, 81]
    networks: {default: {aliases: [app, app], link_local_ips: [169.254.1.2, 169.254.1.2]}}
""")
    for extra in ([], ["--no-normalize"], ["--no-env-resolution"]):
        reference = json.loads(invoke(docker, [*flags, *extra], cwd))
        actual = json.loads(invoke(wick, [*flags, *extra], cwd))
        assert actual == reference, (extra, actual, reference)
        if "--no-normalize" not in extra:
            assert actual["services"]["named"]["build"]["args"] == {"COMPOSE_PROJECT_NAME": "buildpairs"}
            assert actual["services"]["namedlist"]["environment"] == {
                "COMPOSE_PROJECT_NAME": "buildpairs", "WICK_TEST_SHELL": None}
        raw = actual["services"]["raw"]
        assert raw["environment"] == ["A", "WICK_TEST_SHELL", "B=$WICK_TEST_SHELL"]
        assert raw["build"]["args"] == (["A", "WICK_TEST_SHELL"] if "--no-normalize" in extra else None)

    project.write_text(CASES["volume-drivers"])
    for extra in ([], ["--no-normalize"], ["--no-path-resolution"]):
        reference = json.loads(invoke(docker, [*flags, *extra], cwd))
        actual = json.loads(invoke(wick, [*flags, *extra], cwd))
        assert actual == reference, (extra, actual, reference)

    project.write_text(CASES["grant-targets"])
    for extra in ([], ["--no-normalize"]):
        reference = json.loads(invoke(docker, [*flags, *extra], cwd))
        actual = json.loads(invoke(wick, [*flags, *extra], cwd))
        assert actual == reference, (extra, actual, reference)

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
    cwd = directory.resolve() / "environment"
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
    for flag in ("1", "t", "TRUE", "True"):
        assert "UNUSED=" not in check([], ["--environment"], {"COMPOSE_DISABLE_ENV_FILE": flag})
    for flag in ("0", "F", "false"):
        assert "UNUSED=yes" in check([], ["--environment"], {"COMPOSE_DISABLE_ENV_FILE": flag})
    for flag in ("", "yes", "TrUe"):
        check([], ["--environment"], {"COMPOSE_DISABLE_ENV_FILE": flag}, invalid=True)
    for paths in ("", ",,"):
        assert "UNUSED=yes" in check([], ["--environment"], {"COMPOSE_ENV_FILES": paths})
    for flag in ("1", "invalid"):
        settings = {"COMPOSE_ENV_FILES": ",first.env,,second.env,", "COMPOSE_DISABLE_ENV_FILE": flag}
        assert "ORDER=second" in check([], ["--environment"], settings)
        assert "ORDER=first" in check(["--env-file", "first.env"], ["--environment"], settings)
    check([], ["--environment"], {"COMPOSE_FILE": ""}, invalid=True)
    check(["-f", "compose.yaml"], ["--environment"], {"COMPOSE_FILE": ""})
    nested = cwd / "nested"
    nested.mkdir()
    (nested / "compose.yaml").write_text('services: {app: {image: "alpine:${TAG:-fallback}"}}')
    (nested / ".env").write_text("TAG=nested\n")
    default = cwd / ".env"
    original = default.read_text()
    default.write_text("COMPOSE_FILE=nested/compose.yaml\nCOMPOSE_ENV_FILES=missing\n")
    assert check([], ["--images"]) == "alpine:nested\n"
    default.write_text("COMPOSE_FILE=nested/compose.yaml\nCOMPOSE_DISABLE_ENV_FILE=true\nTAG=drop\n")
    assert check([], ["--images"]) == "alpine:fallback\n"
    default.unlink()
    default.mkdir()
    assert "UNUSED=" not in check([], ["--environment"])
    check(["--env-file", ".env"], ["--environment"], invalid=True)
    default.rmdir()
    default.write_text(original)
    check([], ["--environment=false", "--format", "json"])
    check([], ["--environment=invalid"], invalid=True)
    check([], ["--environment", "unknown"], invalid=True)
    quoted = cwd / "quoted.env"
    quoted.write_bytes("\u3000export\fFIRST\u00a0=\u00a0'one' SECOND=\"$FIRST two\" # ok\n"
                       "é=one\n变量=two\nⅦ=three\n𐐀=four\nSLASH='end\\\\' MULTILINE='first\r\nsecond'\n".encode())
    assert "SECOND=one two" in check(["--env-file", quoted.name], ["--environment"])
    saved = project.read_text()
    for field in ("env_file", "label_file"):
        project.write_text(f"name: demo\nservices: {{app: {{image: alpine, {field}: quoted.env}}}}\n")
        check([], ["--environment=false", "--format", "json"])
    project.write_text(saved)
    for key in ("💜", "e\u0301", "A×B"):
        quoted.write_text(f"{key}=invalid\n")
        check(["--env-file", quoted.name], ["--environment"], invalid=True)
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


def compare_display_defaults(docker, wick, directory):
    cwd = directory / "display"
    cwd.mkdir()
    (cwd / "compose.yaml").write_text("""services:
  base: {image: alpine}
  blank: {image: alpine, profiles: [""]}
  dev: {image: alpine, profiles: [dev]}
""")
    clean = {k: v for k, v in os.environ.items() if not k.startswith("COMPOSE_")}
    for defaults, flags, valid in [
        ({}, ["--progress=tty"], True),
        ({}, ["--progress=none"], True),
        ({}, ["--progress=invalid", "--progress="], True),
        ({}, ["--no-ansi", "--ansi=auto"], True),
        ({"COMPOSE_PROGRESS": "invalid"}, [], False),
        ({"COMPOSE_PROGRESS": "invalid"}, ["--progress=plain"], True),
        ({"COMPOSE_ANSI": "never"}, ["--progress=tty"], False),
        ({"COMPOSE_ANSI": "never"}, ["--progress=tty", "--ansi=auto"], False),
        ({"COMPOSE_PROGRESS": "plain"}, ["--ansi=always"], False),
        ({"COMPOSE_PROFILES": "\u00a0dev\u3000"}, [], True),
        ({"COMPOSE_PROFILES": ",dev,"}, [], True),
        ({"COMPOSE_PROFILES": "dev"}, ["--profile", ""], True),
    ]:
        results = []
        for cli in (docker, wick):
            args = [*cli, "-p", "demo", *flags, "config", "--services"]
            result = subprocess.run(args, env={**clean, **defaults}, cwd=cwd, capture_output=True, timeout=5)
            assert (result.returncode == 0 if valid else result.returncode > 0), (args, defaults, result)
            results.append(sorted(result.stdout.splitlines()))
        assert results[0] == results[1], (flags, defaults, results)
    (cwd / ".env").write_text("COMPOSE_ANSI=never\nCOMPOSE_PROGRESS=invalid\n")
    for cli in (docker, wick):
        invoke(cli, ["--progress=tty", "config", "-q"], cwd, invalid=True)
        invoke(cli, ["config", "-q"], cwd)
    print("Matched profile and display defaults and explicit overrides")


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
    for field in ("env_file: missing.env", "label_file: missing.labels", "networks: [missing]",
                  "volumes: [missing:/data]", "configs: [missing]", "secrets: [missing]"):
        source = "services: {other: {image: alpine}, hidden: {image: alpine, " + field
        file.write_text(source + "}}")
        for cli in (docker, wick):
            invoke(cli, ["config", "--images", "other"], cwd, invalid=True)
        file.write_text(source + ", profiles: [dev]}}")
        for cli in (docker, wick):
            assert invoke(cli, ["config", "--images", "other"], cwd).strip() == "alpine"
    file.write_text("""services:
  selected: {image: alpine, network_mode: none}
  omitted: {image: alpine, volumes: [data:/data], configs: [settings], secrets: [key]}
  inactive: {profiles: [dev]}
volumes: {data: {}}
configs: {settings: {content: data}}
secrets: {key: {file: key.txt}}
""")
    args = ["config", "--format=json", "selected"]
    assert json.loads(invoke(docker, args, cwd)) == json.loads(invoke(wick, args, cwd))
    # Validate the active project before --images or a service target
    # can prune an invalid edge or implicitly enable a disabled dependency.
    for label in ("disabled-dependency", "missing-dependency", "cycle", "missing-image", "missing-resources"):
        file.write_text("name: demo\n" + cases[label] + "\n")
        for selector in ("--services", "--profiles", "--images", "--networks", "--volumes"):
            for cli in (docker, wick):
                invoke(cli, ["config", selector], cwd, invalid=True)
    file.write_text("name: demo\n" + cases["disabled-dependency"] + "\n")
    for cli in (docker, wick):
        invoke(cli, ["config", "--format=json", "b"], cwd, invalid=True)
        invoke(cli, ["config", "--no-consistency", "--services"], cwd, invalid=True)
        assert invoke(cli, ["--profile", "dev", "config", "--images", "b"], cwd).strip() == "alpine"
    file.write_text("services: {a: {image: alpine, depends_on: {missing: {condition: service_started, required: false}}}}")
    for cli in (docker, wick):
        invoke(cli, ["config", "--services"], cwd, invalid=True)
        assert invoke(cli, ["config", "--no-consistency", "--services"], cwd).strip() == "a"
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


def compare_home_paths(docker, wick, directory):
    cwd = directory / "home-paths"
    home = cwd / "home"
    library = cwd / "library"
    home.mkdir(parents=True)
    library.mkdir()
    env = dict(HOME=str(home), PWD=str(cwd), PATH=os.environ["PATH"], DOCKER_HOST="unix:///nonexistent")
    if docker == ["docker", "compose"]:
        env["DOCKER_CONFIG"] = os.environ.get("DOCKER_CONFIG", str(Path.home() / ".docker"))
        env["DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND"] = "docker"
    (cwd / ".env").write_text("HOME=/wrong\n")
    (home / "values").write_text("ORIGIN=home\n")
    (home / "src").symlink_to(library, target_is_directory=True)
    project = """services:
  app:
    image: alpine
    build: {context: ~/app, additional_contexts: [lib=~/lib], ssh: [named=~/agent]}
    env_file: [~/values]
    label_file: ~/values
    pre_start: [{command: echo, env_file: ~/values, volumes: ["~/seed:/seed:ro"]}]
    volumes: ["~/data:/data", {type: bind, source: ~/output, target: /output}]
    secrets: [key]
    configs: [cfg]
    develop: {watch: [{action: rebuild, path: ~/src}]}
secrets: {key: {file: ~/key}}
configs: {cfg: {file: ~/cfg}}
"""
    (library / "app.yml").write_text(project)
    for body in (project, "include: [library/app.yml]", """services:
  app: {extends: {file: library/app.yml, service: app}}
secrets: {key: {file: ~/key}}
configs: {cfg: {file: ~/cfg}}
"""):
        (cwd / "compose.yaml").write_text(body)
        for flags in ([], ["--no-interpolate"], ["--no-env-resolution"]):
            results = []
            for cli in (docker, wick):
                result = subprocess.run([*cli, "-p", "demo", "config", "--format=json", *flags],
                                        cwd=cwd, env=env, capture_output=True, text=True, timeout=15)
                assert result.returncode == 0, result
                results.append(json.dumps(json.loads(result.stdout), sort_keys=True, indent=2))
            if results[0] != results[1]:
                raise AssertionError("\n".join(difflib.unified_diff(
                    results[0].splitlines(), results[1].splitlines(), "docker", "wick")))
    (cwd / "compose.yaml").write_text("""services:
  app:
    image: alpine
    build: {context: ~/app, additional_contexts: [lib=~/lib], secrets: [key]}
    volumes: ["~/data:/data"]
    secrets: [key]
    develop: {watch: [{action: rebuild, path: ~/src}]}
secrets: {key: {file: ~/key}}
""")
    for extra in ([], ["--no-interpolate"]):
        args = ["config", "--format=json", "--no-path-resolution", *extra]
        assert json.loads(invoke(docker, args, cwd)) == json.loads(invoke(wick, args, cwd))
    print("Matched home paths in projects, includes and inherited services")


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
    project.write_text("""name: demo
services:
  app: {image: alpine, env_file: [{path: service.env, format: custom}]}
""")
    check(["-q"], invalid=True)
    check(full + ["--no-env-resolution"])
    check(full + ["--no-interpolate"])
    for bad in ("format: true", "format: 42", "required: 1"):
        project.write_text("services: {app: {image: alpine, env_file: [{path: service.env, " + bad + "}]}}")
        for option in ("--no-env-resolution", "--no-interpolate"):
            check(["-q", option], invalid=True)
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
ARRAY[0]=indexed
LEADING= #literal
AFTER_TAB=word	#keep # drop
CONTROLS="\a\b\f\v"
OCTAL="\0123\0377\077\0777\0"
LITERAL='\0123'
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
    with (cwd / "raw.env").open("a") as output:
        output.write('APP:KEY=literal $LOCAL # value  \nRAW[0]=\\0123\n')
    (cwd / "spaced.env").write_text("BAD =value\n")
    (cwd / "bad.env").write_text("BROKEN='unterminated")
    (cwd / "profiles.env").write_text("COMPOSE_PROFILES=ci,debug\n")
    (cwd / "-").write_text("literal=file\n")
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
        if name == "labels":
            modes.extend([["--format", "json", flag] for flag in
                          ("--no-path-resolution", "--no-env-resolution", "--no-interpolate")])
        if name.startswith("profiles-"):
            modes.append(["--profiles"])
            args = {
                "profiles-all": ["--profile", "*"],
                "profiles-repeat": ["--profile=ci", "--profile", "debug"],
                "profiles-env": ["--env-file", "profiles.env"],
                "profiles-override": ["--env-file", "profiles.env", "--profile", "dev"],
            }.get(name, [])
        if name == "service-patterns":
            modes.extend([["--format", "json", *targets] for targets in (
                ["web*"], ["web?"], ["web[1-2]"], ["web[^1]"], ["web[!1]"], [r"w\eb1"],
                ["*"], ["web1", "web*"], ["web3", "web*"], ["--no-normalize", "web*"],
            )])
            modes.extend([["--images", "web*"], ["--hash", "web?,web1"], ["--hash", "web[^2]"]])
            for targets in (["web["], ["web[3]"], ["web1", "unknown*"]):
                for cli in (docker, wick):
                    invoke(cli, [*args, "config", *targets], cwd, invalid=True)
        if name == "profiles-default":
            modes.extend([
                ["--format", "json", "test"],
                ["--format", "json", "test", "debug"],
                ["--format", "json", "--images=false", "--services=false", "shell"],
                ["--services", "unknown"], ["--networks", "test"], ["--volumes", "test"],
                ["--images", "test"], ["--profiles", "test"],
                ["--images", "--profiles"], ["--images", "--services"],
                ["--services", "--services=false", "--images", "test"],
                ["--volumes", "--networks", "--profiles", "--images"],
                ["--profiles=false", "--networks=false", "--volumes=false", "--images"],
            ])
        if name == "no-normalize":
            modes.extend([["--format", "json", "--no-normalize"],
                          ["--format", "json", "--no-normalize=false"],
                          ["--format", "json", "--no-normalize", "--no-env-resolution"],
                          ["--format", "json", "--no-normalize", "--no-env-resolution=false"],
                          ["--format", "json", "--no-normalize", "--no-normalize=false"]])
            modes.extend([mode + ["--no-normalize"] for mode in modes[:7]
                          if mode[0] != "--format"])
            modes.append(["--profiles", "--no-normalize"])
        if name == "yaml-documents":
            modes.extend([["--format", "json", "--no-env-resolution"], ["--format", "json", "app"]])
        if name == "image-pull-policies":
            modes.append(["--format", "json", "--dry-run"])
        if name in ("variables", "labels", "develop"):
            modes.append(["--format", "json", "--no-path-resolution"])
            modes.append(["--hash", "*", "--no-path-resolution"])
        if name in ("variables", "labels", "env-file-formats"):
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
        for selector in ("--images", "--profiles"):
            for cli in (docker, wick):
                invoke(cli, [*args, "config", selector], cwd, invalid=True)
        for selector in ("--services", "--volumes", "--networks"):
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
      cache_from: ["type=gha,scope=app"]
      cache_to: ["type=local,dest=./cache,tag=dev"]
      extra_hosts: ["mirror=192.0.2.20,[::1],192.0.2.10", gateway=host-gateway]
      args: [WICK_TEST_PASS, WICK_TEST_MISSING, WICK_TEST_MASK=$WICK_TEST_TAG]
      dockerfile_inline: |
        FROM alpine
        RUN echo "$$HOME" "$${HOME}"
""")
    result = invoke(wick, ["build", "--print", "--build-arg", "WICK_TEST_SHELL"], cwd)
    target = json.loads(result)["target"]["app"]
    assert target["args"] == {"WICK_TEST_PASS": "project", "WICK_TEST_MASK": "3", "WICK_TEST_SHELL": "shell"}
    assert 'echo "$HOME"' in target["dockerfile-inline"]
    for cli in (docker, wick):
        args = ["build", "--print", "--build-arg", "WICK_TEST_MASK", "--build-arg=WICK_TEST_PASS=",
                "--build-arg", "WICK_TEST_SHELL", "--build-arg", "EXPR=${NAME}:$${HOME}", "app"]
        printed = json.loads(invoke(cli, args, cwd))["target"]["app"]
        assert printed["args"] == {"WICK_TEST_PASS": "", "WICK_TEST_SHELL": "shell",
                                   "EXPR": "$${NAME}:$$${HOME}"}, printed
        assert 'echo "$HOME" "$${HOME}"' in printed["dockerfile-inline"], printed
    for flag, expected in (("--check", "lint"), ("--check=false", None)):
        for cli in (docker, wick):
            doc = json.loads(invoke(cli, ["build", "--print", flag, "app"], cwd))
            target = next(iter(doc["target"].values()))
            assert target.get("call") == expected, (cli, flag, target)
            assert target["cache-from"] == ["type=gha,scope=app"]
            assert target["cache-to"] == ["type=local,dest=./cache,tag=dev"]
            assert target["extra-hosts"] == {"mirror": "192.0.2.20,::1,192.0.2.10", "gateway": "host-gateway"}, target
    file.write_text("""name: demo
services:
  web:
    build:
      context: https://example.invalid/repo.git#main:src
      dockerfile: docker/App
      additional_contexts: [assets=https://example.invalid/assets.tar.gz, base=docker-image://alpine:3]
  api:
    build: git@example.invalid:demo/repo.git
""")
    for extra in ([], ["--check"]):
        cmd = ["build", "--print", *extra]
        reference, actual = [json.loads(invoke(cli, cmd, cwd)) for cli in (docker, wick)]
        for doc in (reference, actual):
            doc["group"]["default"]["targets"].sort()
        assert actual == reference, (cmd, actual, reference)
    file.write_text(CASES["build-platforms"])
    for extra in ([], ["--check"], ["--push"]):
        cmd = ["build", "--print", *extra]
        reference, actual = [json.loads(invoke(cli, cmd, cwd)) for cli in (docker, wick)]
        for doc in (reference, actual):
            doc["group"]["default"]["targets"].sort()
        assert actual == reference, (cmd, actual, reference)
    # Compose v5.8.1 normalizes Bake names before emitting links.
    file.write_text("""name: demo
services:
  api:
    build:
      context: .
      dockerfile: sub/../Custom
      additional_contexts: {first: "service:base.img", second: "service:base_img"}
  base_img: {build: ., platform: linux/arm64}
  base.img: {build: {dockerfile_inline: FROM scratch, platforms: [linux/arm64]}}
""")
    for extra in ([], ["--check"], ["--push"]):
        cmd = ["build", "--print", "api", *extra]
        reference, actual = [json.loads(invoke(cli, cmd, cwd)) for cli in (docker, wick)]
        for doc in (reference, actual):
            doc["group"]["default"]["targets"].sort()
        assert actual == reference, (cmd, actual, reference)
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
      tags: [test/demo:extra, test/demo:extra]
      labels: [flag, team=old, team=new]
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
            targets = doc["target"]
            assert {key: value.get("output", [None])[0] for key, value in targets.items()} == expected, (cli, flags, targets)
            assert sorted(targets["app"]["tags"]) == ["test/demo:app", "test/demo:extra"]
            assert targets["app"]["labels"]["flag"] == "" and targets["app"]["labels"]["team"] == "new"
    for cli in (docker, wick):
        invoke(cli, ["build", "--print", "--push=invalid", "app"], cwd, invalid=True)
    for cli in (docker, wick):
        doc = json.loads(invoke(cli, ["build", "--print", "--push", "--with-dependencies", "dependent"], cwd))
        targets = {key: value["output"][0] for key, value in doc["target"].items()}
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
        assert set(doc["target"]) == expected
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
    compare_display_defaults(docker, wick, cwd)
    compare_consistency(docker, wick, cwd)
    compare_home_paths(docker, wick, cwd)
    compare_path_resolution(docker, wick, cwd)
    compare_no_interpolate(docker, wick, cwd, evidence)
    if destination := os.environ.get("WICK_COMPAT_RESULTS"):
        Path(destination).write_text(json.dumps(evidence, sort_keys=True, indent=2) + "\n")
    print(f"Matched {len(CASES)} projects across 6 config modes and {len(INVALID)} errors")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        compare([str(Path(sys.argv[1]).resolve()), "compose"], Path(directory))
