#!/usr/bin/env bash
# Kafka 4.4 (KRaft, mTLS only). Needs layer 0 first: the broker gets its
# certificate from Vault (pki-kafka, k8s auth role kafka-broker).
# Then grants the read-only ACLs of User:kafka-acl-viewer, the identity of
# `terraform plan` in MR pipelines. Everything else (topics, client ACLs) is
# declared in acme/vault-config (vault-config/kafka.tf).
source "$(dirname "$0")/lib.sh"
require kubectl

log "Deploying Kafka"
k apply -f "$ROOT_DIR/k8s/namespaces.yaml" >/dev/null
apply_with_config kafka kafka statefulset/kafka "$ROOT_DIR/k8s/kafka/kafka.yaml"
k -n kafka rollout status statefulset/kafka --timeout=5m

# kafka-* tools run inside the broker pod with the broker's own identity
# (super user). Small heap: they share the container's memory limit.
kafka_admin() {
  k -n kafka exec -i kafka-0 -c kafka -- env KAFKA_HEAP_OPTS="-Xmx96m" \
    KAFKA_LOG4J_OPTS="-Dlog4j2.configurationFile=/opt/kafka/config/tools-log4j2.yaml" \
    "/opt/kafka/bin/$1" --bootstrap-server localhost:9093 --command-config /tmp/admin.properties "${@:2}"
}
k -n kafka exec -i kafka-0 -c kafka -- sh -c 'cat >/tmp/admin.properties' <<'PROPS'
security.protocol=SSL
ssl.keystore.type=PEM
ssl.keystore.location=/vault/secrets/broker.pem
ssl.truststore.type=PEM
ssl.truststore.location=/vault/secrets/ca.pem
PROPS

wait_for "Kafka answers over mTLS" 120 kafka_admin kafka-acls.sh --list --cluster

log "ACLs for User:kafka-acl-viewer (describe only)"
kafka_admin kafka-acls.sh --add --allow-principal User:kafka-acl-viewer \
  --operation Describe --cluster >/dev/null
kafka_admin kafka-acls.sh --add --allow-principal User:kafka-acl-viewer \
  --operation Describe --operation DescribeConfigs --topic '*' >/dev/null
k -n kafka exec kafka-0 -c kafka -- rm -f /tmp/admin.properties
ok "Kafka ready at $KAFKA_HOST:$KAFKA_PORT (mTLS)"
