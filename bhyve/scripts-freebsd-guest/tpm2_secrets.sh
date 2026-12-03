#!/bin/sh
#
# PROVIDE: tpm2_secrets
# REQUIRE: FILESYSTEMS ldconfig
# KEYWORD: nojail
# BEFORE: fwcfg sshd

. /etc/rc.subr

name="tpm2_secrets"
rcvar="tpm2_secrets_enable"
start_cmd="tpm2_secrets_start"
stop_cmd=":"

: ${tpm2_secrets_enable:="YES"}
: ${tpm2_secrets_mount:="/boot/efi"}
: ${tpm2_secrets_dir:="/var/run/secrets"}

tpm2_secrets_start()
{
    startmsg "Importing secrets from TPM."
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    SECRETS_MOUNT="${tpm2_secrets_mount}" \
    SECRETS_DIR="${tpm2_secrets_dir}" \
        /usr/local/sbin/tpm2-secrets-decrypt
}

load_rc_config $name
run_rc_command "$1"
