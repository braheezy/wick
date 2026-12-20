Docker CLI
docker version --format
docker info
docker context show
docker context create ci
docker login registry.gitlab.com
docker pull <image>
docker run --rm hello-world
docker run -d --name <name> ...
docker run --rm -v ...
docker create -p 127.0.0.1::8080
docker cp
docker start
docker stop -t
docker rm
docker rm -f <name>
docker ps
docker ps -a --format
docker ps -a --filter
docker logs <container>
docker logs --tail 30|50 <container>
docker logs <container> --since=2m|5m
docker inspect <container>
docker inspect -f <go-template> <container>
docker image inspect
docker exec <container> <cmd>
docker exec -i <container> ...
docker exec -u root <container> ...
docker exec -e DB_PASS=... <container> ...
docker exec aops-php-web-blue-1 php -r
docker exec aops-php-web-green-1 mysql -h db -u boppity -p
docker exec aops-php-redis-1 redis-cli PING|KEYS|GET
docker exec aops-php-cron-1 ps aux
docker network create $SHARED_NETWORK
docker network inspect <network> --format=
docker volume create
docker volume inspect aops-php_db-data
docker system prune -af --filter "until=120h"

Docker buildx
docker buildx version
docker buildx create ci --use --driver docker-container
docker buildx inspect --bootstrap
docker buildx build .
docker buildx build .gitlab/ci-image
docker buildx build --platform linux/amd64 -f Dockerfile.playwright -t <image>:<tag> --push .
docker buildx build --platform linux/arm64 -f .gitlab/ci-image/Dockerfile
docker buildx build --platform linux/amd64,linux/arm64 -f .gitlab/ci-image/Dockerfile
docker buildx imagetools create -t <dst> <src>
docker buildx imagetools create <tags> <src-amd64> <src-arm64>
docker buildx imagetools create --annotation "index:io.aops.short_sha=<ref>" ...
docker buildx imagetools inspect <image>

Docker bake
docker buildx bake web
docker buildx bake --builder "$(docker context show)" --set web.platform=linux/<arch> web
docker buildx bake -f docker-bake.hcl ci-<arch>
docker buildx bake -f docker-bake.hcl --set "web-<arch>.output=type=registry" ci-<arch>
docker buildx bake -f docker-bake.hcl ci-php
BUILDX_NO_DEFAULT_ATTESTATIONS=1 docker buildx bake ...

Docker compose
docker compose version
docker compose config -q
docker compose build
docker compose build node node_worker
docker compose pull traefik
docker compose up -d
docker compose up -d --remove-orphans
docker compose up -d --no-recreate
docker compose up -d --force-recreate --no-build <service>
docker compose up -d --force-recreate --no-build --wait web-<color>
docker compose up --wait web-<color>
docker compose up --detach
docker compose down
docker compose restart [<service>]
docker compose ps
docker compose ps -q [<service>]
docker compose ps --format
docker compose ps --status running -q traefik
docker compose logs traefik
docker compose logs -f data-init
docker compose logs --tail=20 web-<color>
docker compose exec web-blue bash
docker compose exec -T web-<color> bash
docker compose exec -T web-<color> curl -s http://localhost/health
docker compose exec -u root web-blue sh -c
docker compose exec -T db bash -c
docker compose exec searchd /entrypoint.sh
docker compose run --rm --no-deps -T <service>
docker compose -f docker-compose.yaml <cmd>
docker compose -f docker-compose.yml -f <override>.yml <cmd>
docker compose --profile db up -d
docker compose --profile db stop db
docker compose --profile search up -d searchd
docker compose --profile server -f docker-compose.yml -f <override> up -d [--force-recreate]
docker-compose ... (legacy fallback)

Compose file syntax
x-env-files: &env-files
x-web-common: &web-common
<<: *web-common
<<: *common-volumes
${VAR:-default}
${VAR:-${OTHER:-default}}
profiles: ["db"|"cron"|"search"|"ld"]
depends_on: condition: service_completed_successfully|service_started
healthcheck:
restart: unless-stopped | "no" | on-failure:10
entrypoint: [...]
command: [...]
env_file:
secrets:
extra_hosts:
build:

Override files
docker-compose.yaml
docker-compose.efs.yml
docker-compose.efs.qa.yml
docker-compose.platform-override.yml

Bake syntax (docker-bake.hcl)
group "default" { targets = [...] }
group "ci-amd64"|"ci-arm64" { targets = [...] }
variable "NAME" { default = "..." }
target "web-base" { context, dockerfile, target, args, secret, tags }
target "web" { inherits = ["web-base"]; load = true; output = [...] }
target "web-amd64"|"web-arm64" { inherits, platforms, push, cache-from, cache-to }
target "deps" { name = "${stage}-${arch}"; matrix = {...}; output = ["type=cacheonly"] }
target "ci-php" { context, dockerfile, target, args, tags }
secret = ["id=phase_service_token,env=PHASE_SERVICE_TOKEN"]
cache-from = ["type=registry,ref=..."]
cache-to = ["type=registry,ref=...,mode=max|min"]
${VAR} interpolation
