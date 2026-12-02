#!/usr/bin/env bash
# Optional: pull the big images on the host and side-load them into the kind node.
# Use when pulls from inside the node are slow or hang (seen with hashicorp/vault).
source "$(dirname "$0")/lib.sh"
require docker kind

IMAGES=(
  gitlab/gitlab-ce:19.6.2-ce.0
  hashicorp/vault:2.2.2
  hashicorp/vault-k8s:1.8.0
  mysql:8.4.13
  redis:7.4.12
  couchbase:community-8.0.2
  clickhouse/clickhouse-server:26.3.77.6-distroless
  apache/kafka:4.4.0
  registry.gitlab.com/gitlab-org/gitlab-runner:alpine-v19.6.1
  busybox:1.37
)
for img in "${IMAGES[@]}"; do
  log "$img"
  docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null
  kind load docker-image "$img" --name "$CLUSTER_NAME" >/dev/null
done
ok "images loaded into kind-$CLUSTER_NAME"
