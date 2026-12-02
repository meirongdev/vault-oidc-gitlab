#!/usr/bin/env bash
# Redis 7.4 (cache) with a bootstrap "vault" ACL user and an acl-saver sidecar.
source "$(dirname "$0")/lib.sh"
require kubectl

log "Deploying Redis"
k apply -f "$ROOT_DIR/k8s/namespaces.yaml" >/dev/null
# acl-saver: static, can run nothing but ACL SAVE; its hash is in users.acl.
if ! k -n redis get secret redis-acl-saver >/dev/null 2>&1; then
  secret_get_or_create redis-acl-saver-password 32 >/dev/null
  k -n redis create secret generic redis-acl-saver --from-file=password="$SECRETS_DIR/redis-acl-saver-password"
fi
bootstrap_secret redis redis-vault-bootstrap redis
apply_with_config redis redis statefulset/redis "$ROOT_DIR/k8s/redis/redis.yaml"
k -n redis rollout status statefulset/redis --timeout=3m
ok "Redis ready"
