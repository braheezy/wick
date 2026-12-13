FROM alpine:3.22.2@sha256:4b7ce07002c69e8f3d704a9c5d6fd3053be500b7f1c69fc0d80990c2ad8dd412 AS tools
WORKDIR /packages
COPY packages.sha256 .
# Fetch exactly the locked ARM64 APKs without consulting a rolling index.
RUN awk '{print "https://dl-cdn.alpinelinux.org/alpine/v3.22/main/aarch64/" $2}' packages.sha256 | \
    xargs -P 4 -n 1 wget -q && \
    sha256sum -c packages.sha256 && \
    apk add --no-network $(awk '{print "./" $2}' packages.sha256)

# kernel.org pub/linux/kernel/v6.x/sha256sums.asc
ADD --checksum=sha256:7b2d2012e6ec4014dd5c4762100e110bc48ee03852ca687afde8a21e85d62608 \
    https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.121.tar.xz /linux.tar.xz
WORKDIR /linux
RUN --network=none tar -xJf /linux.tar.xz --strip-components=1

FROM tools AS build
# Linux Documentation/kbuild/reproducible-builds.rst
ENV ARCH=arm64 KBUILD_BUILD_USER=wisp KBUILD_BUILD_HOST=builder KBUILD_BUILD_VERSION=1 \
    KBUILD_BUILD_TIMESTAMP="2025-01-01 00:00:00 UTC" SOURCE_DATE_EPOCH=1735689600 LC_ALL=C
COPY wisp.config /wisp.config
RUN --network=none make -s KCONFIG_ALLCONFIG=/wisp.config allnoconfig && \
    awk 'NR == FNR { enabled[$0] = 1; next } \
         /^CONFIG_/ && !($0 in enabled) { print "Missing " $0; failed = 1 } \
         END { exit failed }' .config /wisp.config
ARG JOBS=6
RUN --network=none make -s -j"$JOBS" Image
FROM scratch
COPY --from=build /linux/arch/arm64/boot/Image /Image
COPY --from=build /linux/.config /config
