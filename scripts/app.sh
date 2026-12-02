#!/usr/bin/env bash
# Step 8: build, scan and deploy demo-app.
source "$(dirname "$0")/lib.sh"
require docker kind kubectl

IMAGE="demo-app:0.1.0"

log "Building $IMAGE"
docker build -q -t "$IMAGE" "$ROOT_DIR/app" >/dev/null

if [ "${SKIP_SCAN:-0}" != "1" ]; then
  "$ROOT_DIR/scripts/scan-image.sh" "$IMAGE"
fi

log "Loading $IMAGE into kind"
kind load docker-image "$IMAGE" --name "$CLUSTER_NAME" >/dev/null

log "Deploying demo-app"
existed=false
k -n demo-app get deployment demo-app >/dev/null 2>&1 && existed=true
k apply -f "$ROOT_DIR/k8s/demo-app/demo-app.yaml"
# Same image tag after a rebuild: restart so pods pick up the new image.
[ "$existed" = true ] && k -n demo-app rollout restart deployment/demo-app >/dev/null
k -n demo-app rollout status deployment/demo-app --timeout=180s
ok "demo-app ready at $APP_URL"
