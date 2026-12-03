# syntax=docker/dockerfile:1
# Third-party Vault plugins, built from source at a pinned version.
#
# Supply chain:
#  - The plugin source is fetched with `go mod download module@version`, i.e. through
#    the Go module proxy, checked against the public checksum database.
#  - Its dependencies come from OUR go.mod/go.sum (plugins/clickhouse/): upstream
#    pins stale modules with known CVEs (e.g. grpc 1.70), so we keep a reviewed,
#    upgraded dependency set in this repo. `go mod verify` + -mod=readonly make the
#    build fail if anything differs from those hashes.
#  - The build is reproducible (pinned toolchain, -trimpath, no cgo, cross-compiled
#    on the build platform), so plugins/SHA256SUMS holds the reviewed hash per
#    architecture. scripts/plugins.sh fails if a fresh build differs from it, and
#    that same hash is what Vault registers (bootstrap/vault/datastores.tf): Vault
#    refuses to run a binary whose hash does not match.
#  - The image is scanned (Trivy + SBOM, scripts/scan-image.sh).
#  - Vault itself keeps running the official image; an init container copies the
#    binary from this image into its plugin_directory.
FROM --platform=$BUILDPLATFORM golang:1.27.4-bookworm AS build
ARG TARGETOS TARGETARCH
# ContentSquare/vault-plugin-database-clickhouse, main @ 9ca33fa (2026-06-19).
# Reviewed: no network calls besides ClickHouse, SQL built only from Vault-generated
# names/passwords, errors sanitised. Gap: UpdateUser ignores expiration changes, so
# lease renewals do not extend VALID UNTIL (roles use default_ttl == max_ttl).
ARG CLICKHOUSE_PLUGIN_VERSION=v0.1.4-0.20260619151344-9ca33fa4c4da
ENV CGO_ENABLED=0 GOFLAGS="-trimpath -mod=readonly" GOTOOLCHAIN=local
WORKDIR /src
COPY clickhouse/go.mod clickhouse/go.sum /deps/
RUN src="$(go mod download -json github.com/contentsquare/vault-plugin-database-clickhouse@${CLICKHOUSE_PLUGIN_VERSION} | sed -n 's/.*"Dir": "\(.*\)",/\1/p')" \
 && cp -r "$src"/. . && chmod -R u+w . && cp /deps/go.mod /deps/go.sum . \
 && go mod download && go mod verify \
 && GOOS="$TARGETOS" GOARCH="$TARGETARCH" go build -ldflags="-s -w -X main.version=${CLICKHOUSE_PLUGIN_VERSION}" \
      -o /out/vault-plugin-database-clickhouse ./cmd/vault-plugin-database-clickhouse

# `docker buildx build --target binary --output type=local,dest=DIR` (hash per arch)
FROM scratch AS binary
COPY --from=build /out/vault-plugin-database-clickhouse /

FROM busybox:1.37
COPY --from=build --chmod=0555 /out/vault-plugin-database-clickhouse /plugins/
USER 65532:65532
ENTRYPOINT ["/bin/cp", "-p", "/plugins/vault-plugin-database-clickhouse", "/vault/plugins/"]
