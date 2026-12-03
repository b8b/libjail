ARG BASE_IMAGE=ubuntu:26.04

#
# Build a minimal ESP filesystem in /boot/efi.
#
FROM ${BASE_IMAGE} as miniboot

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        linux-image-virtual zfsutils-linux dracut zfs-dracut dmsetup cryptsetup

RUN apt-get update && \
    apt-get install -y --no-install-recommends systemd-boot-efi zstd

RUN set -eux; \
    kv=$(ls /lib/modules | head -1); \
    dracut --force --no-hostonly --kver "$kv" \
        --drivers "virtio_pci virtio_blk virtio_scsi virtio_net virtio_console dm_mod zfs" \
        --add "zfs" \
        --filesystems "ext4 vfat zfs" \
        --force-drivers "fat vfat nls_iso8859_1 nls_cp437 tpm_tis tpm_crb dm_crypt xts aes" \
        --omit "kernel-modules-extra lvm mdraid dmraid multipath fcoe fcoe-uefi" \
        --no-early-microcode \
        --compress zstd --compress-level 19

RUN mkdir -p /boot/efi/EFI/BOOT && \
    cp /usr/lib/systemd/boot/efi/systemd-bootx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI

RUN set -eux; \
    kv=$(ls /lib/modules | head -1); \
    mkdir -p /usr/lib/fwcfg && \
    ( cd /boot && sha256sum vmlinuz-"$kv" initrd.img-"$kv" ) > /usr/lib/fwcfg/boot.sha256

#
# Build VM root filesystem.
#
FROM ${BASE_IMAGE} as rootfs

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        openssh-server \
        systemd-sysv \
        systemd-resolved \
        systemd-timesyncd \
        dbus \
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
        sudo && \
    rm -Rf /var/lib/apt/lists/*

# setup user
RUN if ! getent passwd ubuntu >/dev/null; then \
        useradd --create-home --uid 1001 --user-group \
            --home-dir /home/ubuntu --shell /bin/bash ubuntu; \
    fi; \
    install -d -m 700 -o ubuntu -g "$(id -gn ubuntu)" \
        "$(getent passwd ubuntu | cut -d: -f6)/.ssh"

# setup system settings
RUN mkdir -p /boot/efi && \
    printf 'LABEL=EFISYS\t/boot/efi\tvfat\tumask=0077\t0\t1\n' > /etc/fstab

RUN mkdir -p /etc/systemd/system/serial-getty@.service.d && \
    printf '%s\n' \
        '[Service]' \
        'ExecStart=' \
        'ExecStart=-/usr/sbin/agetty --autologin root --noreset --noclear --issue-file=/etc/issue:/etc/issue.d:/run/issue.d:/usr/lib/issue.d --keep-baud 115200,57600,38400,9600 - ${TERM}' \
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
