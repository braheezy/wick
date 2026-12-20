Docker bake
docker buildx bake --builder "$(docker context show)" --set web.platform=linux/<arch> web
docker buildx bake -f docker-bake.hcl ci-<arch>
docker buildx bake -f docker-bake.hcl --set "web-<arch>.output=type=registry" ci-<arch>
docker buildx bake -f docker-bake.hcl ci-php
