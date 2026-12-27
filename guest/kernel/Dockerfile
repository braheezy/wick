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
# Wick stream only. Linux 6.12.121 net/core/rtnetlink.c rtnetlink_rcv_msg.
# Container tasks have irreversible no_new_privs. Keep their route socket
# queries intact while preventing writes even with CAP_NET_ADMIN.
FROM build AS stream
RUN --network=none echo "b3742c0a847093638dfb7aff326c3f98513199d028696b50a2a04dd3c64332bc  net/core/rtnetlink.c" | sha256sum -c - && \
    sed -i '6691i\	if (kind != RTNL_KIND_GET && task_no_new_privs(current))\n		return -EACCES;' net/core/rtnetlink.c && \
    echo "4b4d27af2da5861fa23901bd57852376725169a5176b9d23fc536fcdb9ed3389  net/core/rtnetlink.c" | sha256sum -c - && \
    make -s -j"$JOBS" Image
FROM scratch AS stream-runtime
COPY --from=stream /linux/arch/arm64/boot/Image /Image
COPY --from=stream /linux/.config /config

# Independent experiment on the unmodified Linux 6.12.121 build.
FROM build AS pipeline
COPY pipeline.h pipeline.sed /linux/fs/fuse/
RUN --network=none echo "b6c99d119928f33f67988a194d0d85de6892cafdc081cd9f3d843690e43100b3  fs/fuse/file.c" | sha256sum -c - && \
    sed -i -f fs/fuse/pipeline.sed fs/fuse/file.c && \
    echo "df4ff4f88c69df5790c5b4f5e4c0e13993570ad49918822da93950ef7b65206f  fs/fuse/file.c" | sha256sum -c - && \
    make -s -j"$JOBS" Image
FROM scratch AS pipeline-test
COPY --from=pipeline /linux/arch/arm64/boot/Image /Image
COPY --from=pipeline /linux/.config /config

# Experimental target only. Pin the input and result of the contextual
# edit to Linux 6.12.121 fs/fuse/inode.c fuse_change_attributes_i.
FROM build AS ctime
COPY ctime.sed /ctime.sed
RUN --network=none echo "b70989de9fee03586f7a8459a266d56856a2f87dc29d02559f543451a43e90d9  fs/fuse/inode.c" | sha256sum -c - && \
    sed -i -f /ctime.sed fs/fuse/inode.c && \
    echo "58f5704d7faa95edc04decc73c37c0902812eb037f7c0f71d6bf27c2f6f037ad  fs/fuse/inode.c" | sha256sum -c - && \
    make -s -j"$JOBS" Image
FROM ctime AS generation
COPY generation.h generation.sed /linux/fs/fuse/
RUN --network=none echo "b6c99d119928f33f67988a194d0d85de6892cafdc081cd9f3d843690e43100b3  fs/fuse/file.c" | sha256sum -c - && \
    echo "8d23215c2987d80cdcc79443176e613ffb096a010871a168b1d1c53ad3b92d28  fs/fuse/fuse_i.h" | sha256sum -c - && \
    sed -i -f fs/fuse/generation.sed fs/fuse/file.c && \
    sed -i -e '92a\	u64 wisp_epoch, wisp_until_ns;' -e '239a\	u64 wisp_generation, wisp_lease, wisp_checked_ns;' fs/fuse/fuse_i.h && \
    make -s -j"$JOBS" Image
FROM scratch AS generation-test
COPY --from=generation /linux/arch/arm64/boot/Image /Image
COPY --from=generation /linux/.config /config

FROM scratch AS cache-test
COPY --from=ctime /linux/arch/arm64/boot/Image /Image
COPY --from=ctime /linux/.config /config

FROM scratch
COPY --from=build /linux/arch/arm64/boot/Image /Image
COPY --from=build /linux/.config /config
