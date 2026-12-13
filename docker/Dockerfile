# RED-SNOW-5.3-Flash engine image: TensorFold's native (Zig) CUDA server, justincasey/TensorFold at the commit
# redsnow.sh pins for ENGINE=native (tag redsnow-native-v1.1.0), for NVIDIA DGX Spark (GB10, sm_121, aarch64).
# Adapted from the GLM-5.3 recipe's docker/Dockerfile (same base model, same engine family).
#
# The fork at ae6404e5 (checked 2026-12-13): .zig-version 0.17.0; build steps `native` and `grammar` exist,
# `video` does not (no video stage here); xgrammar v0.2.8 as its docs require. No engine patches.
#
# One rank per Spark: this image runs on both, the ranks talk over the ConnectX-7 link (NCCL's IB transport plus
# the engine's RoCE all-gather, which dlopens libibverbs: the runtime stage carries rdma-core and the mlx5 provider).
#
# Build context: docker/ (nothing outside it is COPYed). docker/start.sh builds it:
#   docker build -f docker/Dockerfile --build-arg TF_COMMIT=<40 hex> --build-arg ZIG_SHA256=<sha256> \
#     --build-arg DOCKERFILE_SHA=<8 hex> -t redsnow53-tf:<commit12>-<sha8> docker/
# ZIG_CPU defaults to `native`: build on a DGX Spark (rank 0); rank 1 is the same hardware.

ARG CUDA_VERSION=13.3.1
ARG UBUNTU=ubuntu24.04

# ---------------------------------------------------------------------------------------------------------------------
# Toolchain: CUDA devel (nvcc 13.3, g++ 13) plus git/curl/cmake and Zig, its sha256 checked.
FROM nvidia/cuda:${CUDA_VERSION}-devel-${UBUNTU} AS toolchain
ARG ZIG_VERSION=0.17.0
ARG ZIG_SHA256
ARG ZIG_ARCH=aarch64
ARG ZIG_URL=https://ziglang.org/download/${ZIG_VERSION}/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}.tar.xz
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git xz-utils cmake nasm libibverbs-dev \
 && rm -rf /var/lib/apt/lists/*
RUN test -n "${ZIG_SHA256}" || { echo "ZIG_SHA256 build arg is required" >&2; exit 1; } \
 && curl -fsSL --retry 3 -o /tmp/zig.tar.xz "${ZIG_URL}" \
 && echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - \
 && mkdir -p /opt/zig \
 && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 \
 && rm /tmp/zig.tar.xz \
 && ln -s /opt/zig/zig /usr/local/bin/zig \
 && test "$(zig version)" = "${ZIG_VERSION}"

# ---------------------------------------------------------------------------------------------------------------------
# Pinned image decoders for --vision (the server accepts JPEG/WebP only with exactly these releases).
FROM toolchain AS codecs
ARG JPEG_TURBO_VERSION=3.1.4.1
ARG JPEG_TURBO_SHA256=ecae8008e2cc9ade2f2c1bb9d5e6d4fb73e7c433866a056bd82980741571a022
ARG WEBP_VERSION=1.6.0
ARG WEBP_SHA256=e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564
WORKDIR /build
RUN curl -fsSL --retry 3 -o jpeg.tar.gz \
      "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/${JPEG_TURBO_VERSION}/libjpeg-turbo-${JPEG_TURBO_VERSION}.tar.gz" \
 && echo "${JPEG_TURBO_SHA256}  jpeg.tar.gz" | sha256sum -c - \
 && mkdir jpeg && tar -xzf jpeg.tar.gz -C jpeg --strip-components=1 \
 && cmake -S jpeg -B jpeg/out -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/codecs -DCMAKE_INSTALL_LIBDIR=lib \
      -DENABLE_SHARED=ON -DENABLE_STATIC=OFF -DWITH_TURBOJPEG=ON -DWITH_JAVA=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF \
 && cmake --build jpeg/out -j"$(nproc)" --target turbojpeg \
 && install -D -m 0755 "$(readlink -f jpeg/out/libturbojpeg.so.0)" /codecs/lib/libturbojpeg.so.0 \
 && install -D -m 0644 jpeg/LICENSE.md /codecs/LICENSES/libjpeg-turbo-LICENSE.md
RUN curl -fsSL --retry 3 -o webp.tar.gz \
      "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-${WEBP_VERSION}.tar.gz" \
 && echo "${WEBP_SHA256}  webp.tar.gz" | sha256sum -c - \
 && mkdir webp && tar -xzf webp.tar.gz -C webp --strip-components=1 \
 && cmake -S webp -B webp/out -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
      -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF \
      -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF \
      -DWEBP_BUILD_EXTRAS=OFF -DWEBP_BUILD_LIBWEBPMUX=OFF \
 && cmake --build webp/out -j"$(nproc)" --target webpdecoder \
 && install -D -m 0755 "$(readlink -f webp/out/libwebpdecoder.so.3)" /codecs/lib/libwebpdecoder.so.3 \
 && install -D -m 0644 webp/COPYING /codecs/LICENSES/libwebp-COPYING

# ---------------------------------------------------------------------------------------------------------------------
# Engine build: TensorFold at TF_COMMIT (must be exactly that commit), `zig build native grammar`, kernels for SM only.
FROM toolchain AS build
ARG XGRAMMAR_REPO=https://github.com/mlc-ai/xgrammar.git
ARG XGRAMMAR_TAG=v0.2.8
ARG XGRAMMAR_COMMIT=97787376faee5ed8466cfad57c99855e4ce2f6aa
RUN git clone -q --depth 1 --branch "${XGRAMMAR_TAG}" --recurse-submodules "${XGRAMMAR_REPO}" /src/xgrammar \
 && test "$(git -C /src/xgrammar rev-parse HEAD)" = "${XGRAMMAR_COMMIT}"

ARG TF_REPO=https://github.com/justincasey/TensorFold.git
ARG TF_COMMIT
WORKDIR /src/tensorfold
RUN [[ "${TF_COMMIT}" =~ ^[0-9a-f]{40}$ ]] || { echo "TF_COMMIT must be a 40-hex commit" >&2; exit 1; } \
 && git init -q . \
 && git remote add origin "${TF_REPO}" \
 && git fetch -q --depth 1 origin "${TF_COMMIT}" \
 && git checkout -q --detach FETCH_HEAD \
 && test "$(git rev-parse HEAD)" = "${TF_COMMIT}" \
 && echo "TensorFold ${TF_REPO} ${TF_COMMIT}"

ARG ZIG_VERSION=0.17.0
ARG SM=121
ARG ZIG_CPU=native
ARG ZIG_JOBS=
ARG PREFIX=/opt/tensorfold
RUN --mount=type=cache,id=tensorfold-zig-global,target=/root/.cache/zig \
    test "$(cat .zig-version)" = "${ZIG_VERSION}" \
      || { echo "TensorFold needs Zig $(cat .zig-version), ZIG_VERSION=${ZIG_VERSION}" >&2; exit 1; } \
 && start=${SECONDS} \
 && zig build native grammar --prefix "${PREFIX}" --summary failures \
      ${ZIG_JOBS:+-j${ZIG_JOBS}} -Doptimize=fast -Dcpu="${ZIG_CPU}" \
      -Dnvcc=/usr/local/cuda/bin/nvcc -Dsm="${SM}" -Dxgrammar=/src/xgrammar \
 && echo "zig build native grammar: $((SECONDS - start)) s" \
 && "${PREFIX}/native/bin/tensorfold-native" --version

COPY --from=codecs /codecs/lib/ ${PREFIX}/native/lib/
COPY --from=codecs /codecs/LICENSES/ ${PREFIX}/LICENSES/
RUN mkdir -p "${PREFIX}/LICENSES/tensorfold" \
 && cp -r LICENSE NOTICE THIRD_PARTY_NOTICES.md LICENSES "${PREFIX}/LICENSES/tensorfold/" \
 && cp /src/xgrammar/LICENSE "${PREFIX}/LICENSES/xgrammar-Apache-2.0.txt" \
 && { echo "tf_repo=${TF_REPO}"; echo "tf_commit=$(git rev-parse HEAD)"; \
      echo "tf_version=$("${PREFIX}/native/bin/tensorfold-native" --version)"; \
      echo "zig=${ZIG_VERSION} cpu=${ZIG_CPU} sm=${SM} optimize=fast"; echo "arch=$(uname -m)"; \
      echo "nvcc=$(nvcc --version | grep -o 'V[0-9][0-9.]*' | head -1)"; echo "xgrammar=${XGRAMMAR_TAG} ${XGRAMMAR_COMMIT}"; \
    } > "${PREFIX}/BUILD-INFO" \
 && cat "${PREFIX}/BUILD-INFO"

# ---------------------------------------------------------------------------------------------------------------------
# NCCL: the same library upstream's install uses (config/constraints.txt: nvidia-nccl-cu13==2.30.7).
FROM toolchain AS nccl
ARG NCCL_WHEEL=2.30.7
RUN apt-get update && apt-get install -y --no-install-recommends python3-pip python3-venv \
 && rm -rf /var/lib/apt/lists/* \
 && python3 -m venv /tmp/nv \
 && /tmp/nv/bin/pip install -q --no-cache-dir "nvidia-nccl-cu13==${NCCL_WHEEL}" \
 && mkdir -p /opt/nccl \
 && cp -a "$(find /tmp/nv -name 'libnccl.so.2*' -type f | head -1)" /opt/nccl/libnccl.so.2

# ---------------------------------------------------------------------------------------------------------------------
# Runtime: CUDA runtime (cuBLAS, the driver libs come from the host through --gpus) + rdma-core + the pinned NCCL.
FROM nvidia/cuda:${CUDA_VERSION}-runtime-${UBUNTU} AS runtime
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
ARG PREFIX=/opt/tensorfold
ARG TF_REPO=https://github.com/justincasey/TensorFold.git
ARG TF_COMMIT
ARG SM=121
ARG ZIG_VERSION=0.17.0
ARG DOCKERFILE_SHA=dev
RUN apt-get update \
 && apt-get install -y --no-install-recommends libibverbs1 ibverbs-providers rdma-core curl \
 && rm -rf /var/lib/apt/lists/*
COPY --from=nccl /opt/nccl/libnccl.so.2 /opt/nccl/libnccl.so.2
COPY --from=build ${PREFIX}/ ${PREFIX}/
# The wheel's libnccl replaces whatever the base image carries, so every rank loads exactly 2.30.7.
RUN dir=$(dirname "$(find /usr/lib /lib -name 'libnccl.so.2' 2>/dev/null | head -1)") \
 && [[ -n "${dir}" && "${dir}" != . ]] || dir=/usr/lib/$(uname -m)-linux-gnu \
 && rm -f "${dir}"/libnccl.so.2 "${dir}"/libnccl.so.2.[0-9]*.[0-9]* \
 && mv /opt/nccl/libnccl.so.2 "${dir}/libnccl.so.2" && rmdir /opt/nccl \
 && grep -aq '2\.30\.7' "${dir}/libnccl.so.2" && echo "libnccl 2.30.7 in ${dir}" \
 && ldconfig \
 && ln -s "${PREFIX}/native/bin/tensorfold-native" /usr/local/bin/tensorfold-native \
 && tensorfold-native --version
LABEL tf.recipe="redsnow53" \
      tf.engine="zig" \
      tf.repo="${TF_REPO}" \
      tf.commit="${TF_COMMIT}" \
      tf.sm="${SM}" \
      tf.zig="${ZIG_VERSION}" \
      tf.dockerfile="${DOCKERFILE_SHA}"
WORKDIR /workspace
CMD ["tensorfold-native", "--help"]
