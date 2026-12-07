ARG BASE_IMAGE=freebsd-runtime

#
# Build a minimal ESP filesystem in /boot/efi.
#
FROM ${BASE_IMAGE} as miniboot

ARG MODULES="zfs opensolaris geom_eli mac_do pf netgraph ng_socket ng_bridge ng_ether ng_eiface ng_bpf tpm"
ARG MODULES_UNCOMPRESSED="nullfs tmpfs fdescfs"

RUN pkg install -y FreeBSD-bootloader FreeBSD-kernel-generic FreeBSD-utilities FreeBSD-mtree

RUN mkdir -p /miniboot/efi/EFI/BOOT /miniboot/kernel

# add loader config
RUN printf 'autoboot_delay="-1"\nbeastie_disable="YES"\n' > /miniboot/loader.conf

# add boot loader
RUN ln /boot/loader_lua.efi /miniboot/efi/EFI/BOOT/BOOTX64.EFI && \
    cp -r /boot/defaults /boot/loader.conf.d /boot/fonts /boot/lua \
        /boot/loader.help.efi /miniboot/

# add kernel
RUN gzip < /boot/kernel/kernel > /miniboot/kernel/kernel.gz

# add modules
RUN for mod in ${MODULES}; do \
        gzip < /boot/kernel/"$mod".ko > /miniboot/kernel/"$mod".ko.gz; \
        echo "$mod"_load='"YES"' >> /miniboot/loader.conf; \
    done

RUN for mod in ${MODULES_UNCOMPRESSED}; do \
        cp /boot/kernel/"$mod".ko /miniboot/kernel/"$mod".ko; \
        echo "$mod"_load='"YES"' >> /miniboot/loader.conf; \
    done

#
# Build VM root filesystem.
#
FROM ${BASE_IMAGE} as rootfs

RUN add_packages="$(case "$(freebsd-version -u)" in \
        14*) ;; \
        *)   echo "FreeBSD-pam FreeBSD-zstd" ;; \
    esac)"; \
    pkg install -y \
            FreeBSD-acpi \
            FreeBSD-pf \
            FreeBSD-ufs \
            FreeBSD-zfs \
            FreeBSD-mtree \
            FreeBSD-syslogd \
            FreeBSD-newsyslog \
            FreeBSD-geom \
            FreeBSD-dhclient \
            FreeBSD-ssh \
            FreeBSD-vi \
            tpm2-pkcs11 \
            tpm2-tools \
            age \
            ${add_packages} && \
    pkg clean -y && \
    pkg delete -fy pkg && \
    rm -Rf /var/cache/pkg /var/db/pkg/repos

# setup user
RUN pw useradd -n freebsd -m -u 1001 -g staff -G wheel \
        -d /home/freebsd -s /bin/sh -w no && \
    install -d -m 700 -o freebsd -g staff /home/freebsd/.ssh

# setup system settings
RUN mkdir -p /boot/efi /etc/mtree /var/run && \
    : > /firstboot && \
    printf '/dev/gpt/efiboot0\t/boot/efi\tmsdosfs\trw\t2\t2\n' > /etc/fstab && \
    printf 'tmpfs\t/var/run\ttmpfs\trw,nosuid,mode=755\t0\t0\n' >> /etc/fstab && \
    echo 'security.mac.do.rules="gid=0>uid=0,gid=0,+gid=*"' >> /etc/sysctl.conf

ADD scripts-common/tpm2-secrets-decrypt.sh /usr/local/sbin/tpm2-secrets-decrypt
ADD scripts-freebsd-guest/fwcfg.sh /etc/rc.d/fwcfg
ADD scripts-freebsd-guest/tpm2_secrets.sh /etc/rc.d/tpm2_secrets

RUN chmod 555 /etc/rc.d/fwcfg /etc/rc.d/tpm2_secrets && \
    chmod 755 /usr/local/sbin/tpm2-secrets-decrypt && \
    mkdir -p /etc/rc.conf.d && \
    echo 'growfs_enable="YES"' > /etc/rc.conf.d/growfs && \
    printf 'zfs_enable="YES"\nzpool_reguid="zroot"\n' \
        > /etc/rc.conf.d/zpoolreguid && \
    echo 'tpm2_secrets_enable="YES"' > /etc/rc.conf.d/tpm2_secrets && \
    echo 'fwcfg_enable="YES"' > /etc/rc.conf.d/fwcfg && \
    printf 'sshd_enable="YES"\nsshd_flags="%s"\n' \
        "-o 'AuthorizedKeysFile=.ssh/authorized_keys /var/run/secrets/authorized_keys:%u'" \
        > /etc/rc.conf.d/sshd

COPY --from=miniboot /miniboot/ /boot/

RUN bsdtar -cf - --format mtree --one-file-system -C / \
        --exclude ./etc/mtree/root.mtree \
        --exclude ./etc/resolv.conf \
        --exclude '.save-*' . | \
        mtree -C -R nlink > /etc/mtree/root.mtree
