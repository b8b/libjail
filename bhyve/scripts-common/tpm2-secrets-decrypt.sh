#!/bin/sh
set -eu

: "${SECRETS_MOUNT:?SECRETS_MOUNT must be set}"
: "${SECRETS_DIR:?SECRETS_DIR must be set}"

src="$SECRETS_MOUNT"
dst="$SECRETS_DIR"
tpm_srk="${TPM_SRK:-0x81000001}"

[ -r "$src/secrets.tar.age" ] || exit 0

tmp="$(mktemp -d /tmp/secretsXXXXXX)"
trap 'rm -rf "$tmp"' EXIT

tpm2_flushcontext -t 2>/dev/null || true
tpm2_load -C "$tpm_srk" -u "$src/secrets.key.pub" -r "$src/secrets.key.priv" \
    -c "$tmp/secrets.ctx"
tpm2_unseal -c "$tmp/secrets.ctx" > "$tmp/age.min"
tpm2_flushcontext "$tmp/secrets.ctx" 2>/dev/null || true

mkdir -p "$dst"
age -d -i "$tmp/age.min" "$src/secrets.tar.age" | tar -xf - -C "$dst"
