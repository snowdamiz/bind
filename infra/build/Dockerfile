# syntax=docker/dockerfile:1

FROM rust:1.99.0-slim-bookworm@sha256:2c3a22f0a5533ea2dd5a16627bc841228151faa2d4de2644ac9987e4a2f1f2fa AS rust

FROM ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b AS toolchain
ARG TARGETPLATFORM
RUN test "$TARGETPLATFORM" = linux/amd64
ADD --checksum=sha256:8b2a587ffd672c4687e7581dad4b2f6c1bb2ad6b480cd9771ba2ff48e0b8c75d \
    https://apt.llvm.org/llvm-snapshot.gpg.key /etc/apt/keyrings/llvm.asc
RUN chmod 0644 /etc/apt/keyrings/llvm.asc \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential ca-certificates cmake git libedit-dev libssl-dev libzstd-dev pkgconf zlib1g-dev \
    && echo 'deb [signed-by=/etc/apt/keyrings/llvm.asc] https://apt.llvm.org/noble/ llvm-toolchain-noble-21 main' \
        > /etc/apt/sources.list.d/llvm.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends clang-21 libpolly-21-dev lld-21 llvm-21-dev \
    && rm -rf /var/lib/apt/lists/*

COPY --from=rust /usr/local/cargo/ /usr/local/cargo/
COPY --from=rust /usr/local/rustup/ /usr/local/rustup/
ENV CARGO_HOME=/usr/local/cargo RUSTUP_HOME=/usr/local/rustup
ENV LLVM_SYS_211_PREFIX=/usr/lib/llvm-21
ENV PATH="/opt/mesh/bin:${LLVM_SYS_211_PREFIX}/bin:${CARGO_HOME}/bin:${PATH}"

FROM toolchain AS build
WORKDIR /src
COPY vendor/mesh/ vendor/mesh/
COPY scripts/build-mesh scripts/build-mesh
ARG CARGO_BUILD_JOBS
RUN CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=/src/vendor/mesh/scripts/ci-x86_64-linux-gnu-clang \
    bash scripts/build-mesh

FROM toolchain
ARG MESH_REVISION
LABEL io.bind.mesh.revision="${MESH_REVISION}"
COPY --from=build /src/.build/toolchain/bin/meshc /opt/mesh/bin/meshc
COPY --from=build /src/.build/toolchain/lib/libmesh_rt.a \
    /src/.build/toolchain/lib/libmesh_test_rt.a /opt/mesh/lib/
COPY --from=build /src/vendor/mesh/LICENSE /opt/mesh/LICENSE
WORKDIR /workspace
CMD ["meshc", "--version"]
