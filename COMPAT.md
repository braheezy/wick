Docker CLI
docker exec aops-php-web-blue-1 php -r
docker exec aops-php-web-green-1 mysql -h db -u boppity -p
docker exec aops-php-redis-1 redis-cli PING|KEYS|GET

Docker buildx
docker buildx create --name ci --use --driver docker-container (isolated worker via Docker plugin)
docker buildx build --platform linux/amd64 -f Dockerfile.playwright -t <image>:<tag> --push .
docker buildx build --platform linux/amd64,linux/arm64 -f .gitlab/ci-image/Dockerfile

Docker bake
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
docker compose exec web-blue bash
docker compose exec -T web-<color> bash
docker compose exec -T web-<color> curl -s http://localhost/health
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
