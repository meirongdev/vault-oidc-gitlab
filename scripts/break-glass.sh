#!/usr/bin/env bash
# Emergency root access by quorum (Shamir 2 of 3), and its mandatory clean-up.
#
#   scripts/break-glass.sh start   # generate a temporary root token
#   scripts/break-glass.sh end     # revoke it
#
# In real life each key holder submits their own share from their own machine
# (vault operator generate-root -nonce=...); this script plays all holders.
# Keys, the encoded token and the one-time password travel over stdin, never as
# process arguments (`vault operator generate-root -decode` only takes the
# one-time password as -otp=..., visible in the process list).
source "$(dirname "$0")/lib.sh"
require curl jq vault python3

init="$SECRETS_DIR/vault-init.json"
token_file="$SECRETS_DIR/break-glass-token"

case "${1:-start}" in
start)
  [ -s "$init" ] || die "no .secrets/vault-init.json"
  curl -fsS -X DELETE "$VAULT_URL/v1/sys/generate-root/attempt" >/dev/null 2>&1 || true

  log "Starting a generate-root attempt (Vault generates a one-time pad)"
  attempt="$(curl -fsS -X PUT "$VAULT_URL/v1/sys/generate-root/attempt" -d '{}')"
  nonce="$(jq -r .nonce <<<"$attempt")"
  otp="$(jq -r .otp <<<"$attempt")"
  required="$(jq -r .required <<<"$attempt")"

  resp=""
  for i in $(seq 0 $((required - 1))); do
    log "Key holder $((i + 1)) of $required submits a share"
    resp="$(jq -c --arg nonce "$nonce" --argjson i "$i" '{key: .keys_base64[$i], nonce: $nonce}' "$init" |
      curl -fsS -X PUT --data @- "$VAULT_URL/v1/sys/generate-root/update")"
  done
  [ "$(jq -r .complete <<<"$resp")" = "true" ] || die "generate-root did not complete"

  # encoded_token = base64(root token XOR one-time password). printf is a shell
  # builtin, so neither value appears in any process's argv.
  printf '%s\n%s\n' "$(jq -r .encoded_token <<<"$resp")" "$otp" | python3 -I -c '
import base64, sys
encoded, otp = sys.stdin.read().split()
raw = base64.b64decode(encoded + "=" * (-len(encoded) % 4))
if len(raw) != len(otp):
    sys.exit("encoded token and one-time password differ in length")
sys.stdout.write(bytes(a ^ b for a, b in zip(raw, otp.encode())).decode())
' >"$token_file"
  curl -fsS -o /dev/null -H @<(printf 'X-Vault-Token: %s\n' "$(cat "$token_file")") "$VAULT_URL/v1/auth/token/lookup-self" ||
    die "the decoded token does not work"
  ok "Temporary root token written to .secrets/break-glass-token (every use is audited)"
  echo
  echo "    export VAULT_TOKEN=\$(cat .secrets/break-glass-token)"
  echo "    ... do the minimum necessary (e.g. make vault-layer0) ..."
  echo "    make break-glass-end"
  ;;
end)
  if [ -s "$token_file" ]; then
    VAULT_ADDR="$VAULT_URL" VAULT_TOKEN="$(cat "$token_file")" vault token revoke -self >/dev/null 2>&1 || true
    rm -f "$token_file"
    ok "Break-glass root token revoked"
  else
    ok "No break-glass token to revoke"
  fi
  ;;
*)
  die "usage: $0 start|end"
  ;;
esac
