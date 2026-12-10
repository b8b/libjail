#!/bin/sh
#
# Sourced helper for the host side. Starts a swtpm instance that tpm2-tools can
# drive, seals a fresh age identity for this boot, encrypts the secrets tarball
# with it, drops the bundle into the ESP, and stops swtpm again before QEMU
# takes over the state.
#
#   . /tpm2-secrets-encrypt.sh
#   tpm2_secrets_encrypt /work/disk0.img
#
# Environment:
#   SECRETS_SOURCE  directory to pack (default /run/secrets)
#   TPM_STATE, TPM_DATA, TPM_CTRL, TPM_PID, TPM_SRK
#
# Integrity comes from generating a new age identity per call: the recipient
# is never written down, only the TPM-sealed identity is, so an attacker who
# can rewrite the ESP cannot produce a bundle for the next boot. Replaying a
# complete old bundle is still possible.

tpm_state="${TPM_STATE:-/work/tpm/state}"
tpm_data="${TPM_DATA:-/work/tpm/socket}"
tpm_ctrl="${TPM_CTRL:-/work/tpm/socket.ctrl}"
tpm_pid="${TPM_PID:-/work/tpm/server.pid}"
tpm_run_pid="${TPM_RUN_PID:-/work/tpm/run.pid}"
tpm_srk="${TPM_SRK:-0x81000001}"

tpm_wait_socket()
{
    _tpm_i=0
    while [ ! -S "$1" ] && [ "$_tpm_i" -lt 50 ]; do
        _tpm_i=$((_tpm_i + 1))
        sleep 0.1
    done
    [ -S "$1" ]
}

tpm_stop()
{
    [ -s "$tpm_pid" ] || return 0
    _tpm_pid="$(cat "$tpm_pid")"
    kill "$_tpm_pid" 2>/dev/null || true
    _tpm_i=0
    while kill -0 "$_tpm_pid" 2>/dev/null && [ "$_tpm_i" -lt 50 ]; do
        _tpm_i=$((_tpm_i + 1))
        sleep 0.1
    done
}

tpm_setup()
{
    mkdir -p "$tpm_state"

    if ! [ -S "$tpm_data" ]; then
        swtpm socket --tpm2 --tpmstate dir="$tpm_state" \
            --flags not-need-init,startup-clear \
            --server type=unixio,path="$tpm_data" \
            --ctrl type=unixio,path="$tpm_ctrl" \
            --pid file="$tpm_pid" --daemon
    fi

    if ! tpm_wait_socket "$tpm_data"; then
        echo "tpm_setup: $tpm_data did not appear" >&2
        return 1
    fi

    TPM2TOOLS_TCTI="swtpm:path=$tpm_data"
    export TPM2TOOLS_TCTI

    if ! tpm2_readpublic -c "$tpm_srk" >/dev/null 2>&1; then
        _tpm_tmp="$(mktemp -d /tmp/tpm-setupXXXXXX)"
        tpm2_createprimary -C o -c "$_tpm_tmp/primary.ctx"
        tpm2_evictcontrol -C o -c "$_tpm_tmp/primary.ctx" "$tpm_srk"
        tpm2_flushcontext -t
        rm -rf "$_tpm_tmp"
    fi
}

tpm_teardown()
{
    tpm_stop
    rm -f "$tpm_pid" "$tpm_data" "$tpm_ctrl"
}

tpm_secrets_encrypt()
{
    (
        set -eu
        trap 'tpm_teardown' EXIT HUP INT TERM

        secrets_source="$1"
        esp_image="$2"

        tpm_setup

        tmp="$(mktemp -d /tmp/secretsXXXXXX)"
        mkdir -p "$tmp/esp"

        age-keygen -pq=false -o "$tmp/age.key" 2>/dev/null
        recipient="$(age-keygen -y "$tmp/age.key")"
        grep '^AGE-SECRET-KEY-' "$tmp/age.key" > "$tmp/age.min"

        tpm2_create -C "$tpm_srk" -i "$tmp/age.min" \
            -u "$tmp/secrets.key.pub" -r "$tmp/secrets.key.priv"

        mkdir -p "$secrets_source"
        tar -C "$secrets_source" -cf - . |
            age -r "$recipient" -o "$tmp/esp/secrets.tar.age"
        cp "$tmp/secrets.key.pub" "$tmp/secrets.key.priv" "$tmp/esp"/

        espadm --image "$esp_image" --add "$tmp/esp" --force

        rm -rf "$tmp"
        tpm_teardown
    )
}

# Start swtpm with only the control socket.
tpm_start()
{
    if [ -S "$tpm_ctrl" ]; then
        return 0
    fi

    swtpm socket --tpm2 --tpmstate dir="$tpm_state" \
        --flags not-need-init,startup-clear \
        --ctrl type=unixio,path="$tpm_ctrl" \
        --pid file="$tpm_run_pid" --daemon

    if ! tpm_wait_socket "$tpm_ctrl"; then
        echo "tpm_start: $tpm_ctrl did not appear" >&2
        return 1
    fi
}

# Start swtpm with both sockets for bhyve's TPM backend.
tpm_start_bhyve()
{
    if [ -S "$tpm_data" ] && [ -S "$tpm_ctrl" ]; then
        return 0
    fi

    swtpm socket --tpm2 --tpmstate dir="$tpm_state" \
        --flags not-need-init,startup-clear \
        --server type=unixio,path="$tpm_data" \
        --ctrl type=unixio,path="$tpm_ctrl" \
        --pid file="$tpm_run_pid" --daemon

    if ! tpm_wait_socket "$tpm_data" || ! tpm_wait_socket "$tpm_ctrl"; then
        echo "tpm_start_bhyve: swtpm sockets did not appear" >&2
        return 1
    fi
}
