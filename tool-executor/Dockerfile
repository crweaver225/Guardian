# Build context: tool-executor/
FROM haskell:9.6 AS build

WORKDIR /build
COPY stack.yaml guardian-tool-executor.cabal ./
RUN stack setup && stack build --only-dependencies

COPY src ./src
COPY app ./app
RUN stack install --local-bin-path /out

# Runtime image — needs Docker CLI to spawn sandbox containers
FROM ubuntu:22.04
RUN apt-get update && apt-get install -y --no-install-recommends \
      docker.io libgmp10 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build /out/guardian-tool-executor /usr/local/bin/guardian-tool-executor

RUN mkdir -p /workspace
VOLUME ["/workspace"]

EXPOSE 8002
CMD ["guardian-tool-executor"]
