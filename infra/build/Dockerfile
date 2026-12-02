# syntax=docker/dockerfile:1

# Rust is content-addressed, not fetched from a mutable version tag.
FROM rust:1.99.0-slim-bookworm@sha256:2c3a22f0a5533ea2dd5a16627bc841228151faa2d4de2644ac9987e4a2f1f2fa AS rust

FROM ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
ARG TARGETPLATFORM
RUN test "$TARGETPLATFORM" = linux/amd64
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential ca-certificates cmake curl git libedit-dev libffi-dev libncurses-dev \
        libssl-dev libxml2-dev libzstd-dev pkgconf xz-utils zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

# Use the same verified LLVM release as the Mesh toolchain workflow (#5).
# Keep its compiler/linker, resource headers and LLVM development libraries;
# do not install a moving llvm-21 package.
ENV LLVM_SYS_211_PREFIX=/opt/llvm
RUN set -eux; \
    archive=LLVM-21.1.8-Linux-X64.tar.xz; \
    curl -fsSL --retry 3 "https://github.com/llvm/llvm-project/releases/download/llvmorg-21.1.8/$archive" \
        -o "/tmp/$archive"; \
    echo "b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b  /tmp/$archive" | sha256sum -c -; \
    mkdir -p "$LLVM_SYS_211_PREFIX"; \
    distribution=${archive%.tar.xz}; \
    tar -I 'xz -T0' -xf "/tmp/$archive" --strip-components=1 \
        -C "$LLVM_SYS_211_PREFIX" --wildcards \
        "$distribution/bin/llvm-config" "$distribution/bin/clang" "$distribution/bin/clang-21" \
        "$distribution/bin/ld.lld" "$distribution/bin/lld" "$distribution/include" \
        "$distribution/lib/libLLVM*" "$distribution/lib/libPolly*" "$distribution/lib/clang"; \
    rm "/tmp/$archive"; \
    echo "$LLVM_SYS_211_PREFIX/lib" > /etc/ld.so.conf.d/mesh-llvm.conf; \
    ldconfig; \
    test "$("$LLVM_SYS_211_PREFIX/bin/llvm-config" --version)" = 21.1.8

COPY --from=rust /usr/local/cargo/ /usr/local/cargo/
COPY --from=rust /usr/local/rustup/ /usr/local/rustup/
ENV CARGO_HOME=/usr/local/cargo RUSTUP_HOME=/usr/local/rustup RUSTUP_TOOLCHAIN=1.99.0
ENV PATH="/opt/mesh/bin:${LLVM_SYS_211_PREFIX}/bin:${CARGO_HOME}/bin:${PATH}"

# The reusable toolchain job builds from the entire clean, Git-backed
# vendor/mesh checkout (including tracked third_party crates). The checked
# artifact, not a filtered source tree or copied .git pointer, enters Docker.
# The named context is mounted read-only so the tarball is not an image layer.
ARG MESH_REVISION
RUN --mount=type=bind,from=mesh-artifact,target=/artifact \
    set -eux; \
    mkdir -p /opt/mesh; \
    tar -xzf "/artifact/mesh-toolchain-${MESH_REVISION}-linux-x86_64-build-image.tar.gz" \
        --no-same-owner -C /opt/mesh
COPY vendor/mesh/LICENSE /opt/mesh/LICENSE
COPY --chmod=0755 infra/build/verify-image /opt/mesh/bin/verify-build-image
RUN --network=none verify-build-image "$MESH_REVISION"
LABEL io.bind.mesh.revision="${MESH_REVISION}"
WORKDIR /workspace
CMD ["meshc", "--version"]
