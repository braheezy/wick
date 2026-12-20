Docker CLI
docker login registry.gitlab.com
docker run --rm hello-world
docker run -d --name <name> ...
docker create -p 127.0.0.1::8080
docker cp
docker start
docker stop -t
docker rm
docker rm -f <name>
docker ps -a --filter (beyond status and label)
docker logs --tail 30|50 <container>
docker logs <container> --since=2m|5m
docker exec -i <container> ...
docker exec -u root <container> ...
docker exec aops-php-web-blue-1 php -r
docker exec aops-php-web-green-1 mysql -h db -u boppity -p
docker exec aops-php-redis-1 redis-cli PING|KEYS|GET
docker exec aops-php-cron-1 ps aux
docker network create $SHARED_NETWORK
docker network inspect <network> --format=
docker system prune -af --filter "until=120h"

Docker buildx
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
docker compose build
docker compose build node node_worker
docker compose pull traefik
docker compose up -d --remove-orphans
docker compose logs -f data-init
docker compose exec web-blue bash
docker compose exec -T web-<color> bash
docker compose exec -T web-<color> curl -s http://localhost/health
docker compose exec -u root web-blue sh -c
docker compose exec -T db bash -c
docker compose exec searchd /entrypoint.sh
docker compose --profile search up -d searchd
docker compose --profile server -f docker-compose.yml -f <override> up -d [--force-recreate]
docker-compose ... (legacy fallback)

Compose file syntax
<<: *common-volumes
restart: unless-stopped | "no" | on-failure:10
secrets:
build:

Bake syntax (docker-bake.hcl)
group "ci-amd64"|"ci-arm64" { targets = [...] }
target "web-base" { context, dockerfile, target, args, secret, tags }
target "web" { inherits = ["web-base"]; load = true; output = [...] }
target "web-amd64"|"web-arm64" { inherits, platforms, push, cache-from, cache-to }
target "deps" { name = "${stage}-${arch}"; matrix = {...}; output = ["type=cacheonly"] }
target "ci-php" { context, dockerfile, target, args, tags }
cache-from = ["type=registry,ref=..."]
cache-to = ["type=registry,ref=...,mode=max|min"]
