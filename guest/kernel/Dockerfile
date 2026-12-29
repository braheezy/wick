FROM alpine:3.22.2@sha256:4b7ce07002c69e8f3d704a9c5d6fd3053be500b7f1c69fc0d80990c2ad8dd412 AS tools
WORKDIR /packages
COPY packages.sha256 .
# Fetch exactly the locked ARM64 APKs without consulting a rolling index.
RUN awk '{print "https://dl-cdn.alpinelinux.org/alpine/v3.22/main/aarch64/" $2}' packages.sha256 | \
    xargs -P 4 -n 1 wget -q && \
    sha256sum -c packages.sha256 && \
    apk add --no-network $(awk '{print "./" $2}' packages.sha256)

# kernel.org pub/linux/kernel/v7.x/sha256sums.asc
ADD --checksum=sha256:59e4a4492710120c2bbbb4308a230137d40e5c3addfda656ef443153f02c5db6 \
    https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.4.tar.xz /linux.tar.xz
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
# Independent experiment on the unmodified Linux 7.4 build.
FROM build AS pipeline
COPY pipeline.h pipeline.sed /linux/fs/fuse/
RUN --network=none echo "3b1a161967ba68b71174ab42d3f7a2b7b815c282af398c14fb6a9b5d4a0a65ee  fs/fuse/file.c" | sha256sum -c - && \
    sed -i -f fs/fuse/pipeline.sed fs/fuse/file.c && \
    echo "5e81ec8071079ca84164976a985bda8d4f5f648fae7ac9a2f5c8c87f3748cdfb  fs/fuse/file.c" | sha256sum -c - && \
    make -s -j"$JOBS" Image
FROM scratch AS pipeline-test
COPY --from=pipeline /linux/arch/arm64/boot/Image /Image
COPY --from=pipeline /linux/.config /config

# Pin the input and result of the contextual
# edit to Linux 7.4 fs/fuse/inode.c fuse_change_attributes_i.
FROM build AS ctime
COPY ctime.sed /ctime.sed
RUN --network=none echo "3efba3ef2219dd90b1b47cf370689c304b47c56f8634aec0e8302389539092f0  fs/fuse/inode.c" | sha256sum -c - && \
    sed -i -f /ctime.sed fs/fuse/inode.c && \
    echo "3cba27554b3fa64823599e694102d731632d6bd6f649dbc82dec032cd4d6a290  fs/fuse/inode.c" | sha256sum -c - && \
    make -s -j"$JOBS" Image
FROM ctime AS generation
COPY generation.h generation.sed /linux/fs/fuse/
RUN --network=none echo "3b1a161967ba68b71174ab42d3f7a2b7b815c282af398c14fb6a9b5d4a0a65ee  fs/fuse/file.c" | sha256sum -c - && \
    echo "cfa2b365065ee1bbe3e02dcb5b9933b784c58c1f4782efe72ecb3d76a582a771  fs/fuse/fuse_i.h" | sha256sum -c - && \
    sed -i -f fs/fuse/generation.sed fs/fuse/file.c && \
    sed -i -e '132a\	u64 wisp_epoch, wisp_until_ns, wisp_pending;' -e '317a\	u64 wisp_generation, wisp_lease, wisp_checked_ns;' fs/fuse/fuse_i.h && \
    echo "323766097b9302bcfd672f4cc59b8f509174c7c01b1b9f1bab280a96bb275bf7  fs/fuse/file.c" | sha256sum -c - && \
    echo "82a5d356353052fcb1af47ff17849d4a4531dfa34a9fec4bd6f7a7ae8f7cc8c1  fs/fuse/fuse_i.h" | sha256sum -c - && \
    make -s -j"$JOBS" Image
# Wick stream only. Linux 7.4 net/core/rtnetlink.c rtnetlink_rcv_msg.
# Container tasks have irreversible no_new_privs. Keep their route socket
# queries intact while preventing writes even with CAP_NET_ADMIN.
FROM generation AS stream
COPY filemap.sed /filemap.sed
RUN --network=none echo "5adbdd9b171a35acb898fa488e36e268f9b72adbef6009bb4181b8d34519cef1  mm/filemap.c" | sha256sum -c - && \
    sed -i -f /filemap.sed mm/filemap.c && \
    echo "bf59bfb281c34fb690125b6f567a689bcdbd14ae57cc5d83aaf9dbf7959c30c9  mm/filemap.c" | sha256sum -c -
RUN --network=none echo "31749eef553d4442001a31fbcdad67b2a1759a4820d5827a4fbed5e428f9c958  net/core/rtnetlink.c" | sha256sum -c - && \
    sed -i '7112i\	if (kind != RTNL_KIND_GET && task_no_new_privs(current))\n		return -EACCES;' net/core/rtnetlink.c && \
    echo "4c1b8f12f2a55328d3e226080a9b0c54ee292f54bb4e04398146e015d6bd2b71  net/core/rtnetlink.c" | sha256sum -c - && \
    make -s -j"$JOBS" Image
FROM scratch AS stream-runtime
COPY --from=stream /linux/arch/arm64/boot/Image /Image
COPY --from=stream /linux/.config /config

FROM scratch AS generation-test
COPY --from=generation /linux/arch/arm64/boot/Image /Image
COPY --from=generation /linux/.config /config

FROM scratch AS cache-test
COPY --from=ctime /linux/arch/arm64/boot/Image /Image
COPY --from=ctime /linux/.config /config

FROM scratch
COPY --from=build /linux/arch/arm64/boot/Image /Image
COPY --from=build /linux/.config /config
