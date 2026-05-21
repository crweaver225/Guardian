# Build context must be the repo root (docker-compose sets this).
#
# Stage 1: build libguardian_llama.so + libllama.so from C++
FROM ubuntu:22.04 AS build-ffi
RUN apt-get update && apt-get install -y --no-install-recommends \
      cmake g++ git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY core-ffi/ ./core-ffi/
RUN mkdir -p core-ffi/build \
 && cd core-ffi/build \
 && cmake .. -DCMAKE_INSTALL_PREFIX=/ffi-install \
 && make -j"$(nproc)" \
 && make install

# Stage 2: build the Haskell inference server, linking against the C libraries
FROM haskell:9.6 AS build-hs
RUN apt-get update && apt-get install -y --no-install-recommends \
      libstdc++-12-dev \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build-ffi /ffi-install /ffi-install

WORKDIR /build
COPY inference-server/stack.yaml inference-server/guardian-inference.cabal ./
RUN stack setup \
 && stack build --only-dependencies \
      --extra-lib-dirs=/ffi-install/lib \
      --extra-include-dirs=/ffi-install/include

COPY inference-server/src ./src
RUN stack install \
      --local-bin-path /out \
      --extra-lib-dirs=/ffi-install/lib \
      --extra-include-dirs=/ffi-install/include

# Stage 3: minimal runtime image
FROM ubuntu:22.04
RUN apt-get update && apt-get install -y --no-install-recommends \
      libstdc++6 libgomp1 libgmp10 \
    && rm -rf /var/lib/apt/lists/*

# Copy the shared C libraries and the Haskell binary
COPY --from=build-ffi /ffi-install/lib /usr/local/lib
COPY --from=build-hs  /out/guardian-inference /usr/local/bin/guardian-inference
RUN ldconfig

EXPOSE 8001
CMD ["guardian-inference"]
