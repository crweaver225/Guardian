# ---- build stage ----
FROM haskell:9.6 AS build

WORKDIR /build

# Cache dependency build separately from source
COPY stack.yaml guardian-proxy.cabal ./
RUN stack setup && stack build --only-dependencies

COPY src ./src
RUN stack install --local-bin-path /out

# ---- runtime stage ----
FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends libgmp10 ca-certificates \
 && rm -rf /var/lib/apt/lists/*

COPY --from=build /out/guardian-proxy /usr/local/bin/guardian-proxy

EXPOSE 8000

CMD ["guardian-proxy"]
