#!/usr/bin/env bash
# Build the third-party Vault plugin image, check the binary against the
# reviewed hash in plugins/SHA256SUMS, scan it and load it into kind.
# A hash mismatch means the build is not what was reviewed: stop.
source "$(dirname "$0")/lib.sh"
require docker kind

IMAGE="$PLUGINS_IMAGE"
PLUGIN=vault-plugin-database-clickhouse

log "Building $IMAGE"
docker build -q -t "$IMAGE" "$ROOT_DIR/plugins" >/dev/null

arch="$(node_arch)"
expected="$(plugin_sha256 "$PLUGIN")"
actual="$(docker run --rm --entrypoint sha256sum "$IMAGE" "/plugins/$PLUGIN" | cut -d' ' -f1)"
[ "$actual" = "$expected" ] ||
  die "$PLUGIN (linux/$arch) sha256 $actual does not match plugins/SHA256SUMS ($expected)"
ok "$PLUGIN linux/$arch matches the reviewed sha256 ${expected:0:12}…"

if [ "${SKIP_SCAN:-0}" != "1" ]; then
  "$ROOT_DIR/scripts/scan-image.sh" "$IMAGE"
fi

log "Loading $IMAGE into kind"
kind load docker-image "$IMAGE" --name "$CLUSTER_NAME" >/dev/null
ok "$IMAGE loaded"
