ARG BASE_IMAGE=ubuntu:26.04

#
# Build a minimal ESP filesystem in /boot/efi.
#
FROM ${BASE_IMAGE} as miniboot

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        linux-image-virtual zfsutils-linux dracut zfs-dracut dmsetup cryptsetup \
        systemd-sysv binutils zstd

RUN apt-get update && \
    apt-get install -y --no-install-recommends systemd-boot-efi || \
    apt-get install -y --no-install-recommends systemd

RUN set -eux; \
    kv=$(basename "$(ls -d /lib/modules/* | sort -V | tail -1)"); \
    DRACUT_NO_MKNOD=1 dracut --force --no-hostonly --kver "$kv" \
        --drivers "virtio_blk virtio_scsi virtio_net zfs" \
        --add "zfs" \
        --filesystems "zfs" \
        --force-drivers "nls_iso8859_1" \
        --omit "kernel-modules-extra lvm mdraid dmraid multipath fcoe fcoe-uefi" \
        --no-early-microcode \
        --compress zstd 2>&1 | tee /tmp/dracut.log; \
    ! grep -qE '^dracut\[[EF]\]|^dracut: FAILED|^dracut-install: ERROR' /tmp/dracut.log

RUN mkdir -p /boot/efi/EFI/BOOT && \
    cp /usr/lib/systemd/boot/efi/systemd-bootx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI

RUN set -eux; \
    kv=$(basename "$(ls -d /lib/modules/* | sort -V | tail -1)"); \
    mkdir -p /usr/lib/fwcfg && \
    ( cd /boot && sha256sum vmlinuz-"$kv" initrd.img-"$kv" ) > /usr/lib/fwcfg/boot.sha256

#
# Build VM root filesystem.
#
FROM ${BASE_IMAGE} as rootfs

RUN apt-get update && \
    kv="$(apt-cache depends linux-image-virtual | sed -n 's/.*Depends: linux-image-\(.*\)-generic$/\1/p')" && \
    test -n "$kv" && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        openssh-server \
        systemd \
        systemd-sysv \
        dbus \
        dbus-user-session \
        libpam-systemd \
        libnss-systemd \
        udev \
        kmod \
        cryptsetup \
        dmsetup \
        tpm2-tools \
        age \
        procps \
        iproute2 \
        tzdata \
        login \
        sudo \
        zfsutils-linux \
        "linux-modules-$kv-generic" && \
    if ! [ -e /lib/systemd/system/systemd-resolved.service ]; then \
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            systemd-resolved systemd-timesyncd; \
    fi && \
    apt-get clean && \
    rm -Rf /var/lib/apt/lists/* /var/cache/apt/*.bin \
        /usr/lib/udev/hwdb.bin /usr/lib/udev/hwdb.d && \
    : > /etc/machine-id && \
    rm -f /var/lib/dbus/machine-id /etc/ssh/ssh_host_*

# setup user
RUN if ! getent passwd ubuntu >/dev/null; then \
        useradd --create-home --uid 1001 --user-group \
            --home-dir /home/ubuntu --shell /bin/bash ubuntu; \
    fi; \
    if ! grep -q '^ubuntu:' /etc/subuid; then \
        usermod --add-subuids 100000-165535 ubuntu; \
    fi; \
    if ! grep -q '^ubuntu:' /etc/subgid; then \
        usermod --add-subgids 100000-165535 ubuntu; \
    fi; \
    install -d -m 700 -o ubuntu -g "$(id -gn ubuntu)" \
        "$(getent passwd ubuntu | cut -d: -f6)/.ssh"

RUN test -e /usr/lib/systemd/user/dbus.socket && \
    test -e /usr/lib/systemd/user/dbus.service && \
    test -n "$(find -L /lib /usr/lib -path '*/security/pam_systemd.so' -print -quit 2>/dev/null)"

# setup system settings
RUN mkdir -p /boot/efi && \
    printf 'LABEL=EFISYS\t/boot/efi\tvfat\tumask=0077\t0\t1\n' > /etc/fstab

RUN agetty_exec="$( \
        sed -ne "/^ExecStart=/s/agetty /agetty -a root /p" \
        < /lib/systemd/system/serial-getty@.service | sed -e "s/ -o '.*'//" \
    )"; \
    mkdir -p /etc/systemd/system/serial-getty@.service.d && \
    printf '%s\n' \
        '[Service]' \
        'ExecStart=' \
        "$agetty_exec" \
        > /etc/systemd/system/serial-getty@.service.d/autologin.conf && \
    printf '%s\n' 'ubuntu ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/ubuntu && \
    chmod 440 /etc/sudoers.d/ubuntu

RUN systemctl --root=/ enable ssh.socket dbus.socket systemd-networkd && \
    mkdir -p /root/.ssh && \
    chmod 700 /root/.ssh

RUN mkdir -p /etc/ssh/sshd_config.d && \
    printf '%s\n' \
        'AuthorizedKeysFile .ssh/authorized_keys /run/secrets/authorized_keys:%u' \
        > /etc/ssh/sshd_config.d/10-tpm2-secrets.conf

ADD scripts-linux-guest/fwcfg.sh /usr/local/sbin/fwcfg
ADD scripts-linux-guest/fwcfg.service /etc/systemd/system/fwcfg.service
RUN chmod 755 /usr/local/sbin/fwcfg && \
    systemctl --root=/ enable fwcfg.service

ADD scripts-common/tpm2-secrets-decrypt.sh /usr/local/sbin/tpm2-secrets-decrypt
ADD scripts-linux-guest/tpm2-secrets.service /etc/systemd/system/tpm2-secrets.service
RUN chmod 755 /usr/local/sbin/tpm2-secrets-decrypt && \
    systemctl --root=/ enable tpm2-secrets.service

COPY --from=miniboot /boot/ /boot/
COPY --from=miniboot /usr/lib/fwcfg /usr/lib/fwcfg

RUN set -eux; \
    kv=$(cd /boot && ls -d vmlinuz-*); \
    test -d "/lib/modules/${kv#vmlinuz-}"
