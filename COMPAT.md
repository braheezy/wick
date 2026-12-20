Docker CLI
docker exec aops-php-web-blue-1 php -r
docker exec aops-php-web-green-1 mysql -h db -u boppity -p
docker exec aops-php-redis-1 redis-cli PING|KEYS|GET

Docker buildx
docker buildx create --name ci --use --driver docker-container (isolated worker via Docker plugin)
docker buildx build --platform linux/amd64 -f Dockerfile.playwright -t <image>:<tag> --push . (verify browser dependencies)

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
docker compose exec web-blue bash (interactive TTY)
docker compose exec -T web-<color> curl -s http://localhost/health (service bind on port 80 denied, verified on 8080)
docker compose --profile search up -d searchd
docker compose --profile server -f docker-compose.yml -f <override> up -d [--force-recreate]

Compose file syntax
<<: *common-volumes
restart: unless-stopped | "no" | on-failure:10
secrets:
build:
