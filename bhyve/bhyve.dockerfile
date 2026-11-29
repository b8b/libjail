ARG BASE_IMAGE=freebsd-runtime:15.1

#
# Build VM boot filesystem
#
FROM ${BASE_IMAGE} as bootfs

ARG MODULES="zfs opensolaris mac_do pf netgraph ng_socket ng_bridge ng_eiface ng_bpf"

RUN pkg install -y FreeBSD-bootloader FreeBSD-kernel-generic FreeBSD-utilities

RUN mkdir -p /boot/efi/EFI/BOOT /boot/efi/boot/kernel

# add loader config
RUN printf 'autoboot_delay="-1"\nbeastie_disable="YES"\n' > /boot/efi/boot/loader.conf

# add boot loader
RUN loader=/boot/loader.efi; \
    [ -f "$loader" ] || loader=/boot/loader_lua.efi; \
    ln "$loader" /boot/efi/EFI/BOOT/BOOTX64.EFI && \
    cp -r /boot/defaults /boot/loader.conf.d /boot/fonts /boot/lua /boot/efi/boot/

# add kernel
RUN gzip < /boot/kernel/kernel > /boot/efi/boot/kernel/kernel.gz

# add modules
RUN for mod in ${MODULES}; do \
        gzip < /boot/kernel/"$mod".ko > /boot/efi/boot/kernel/"$mod".ko.gz; \
        echo "$mod"_load='"YES"' >> /boot/efi/boot/loader.conf; \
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
            FreeBSD-zfs \
            FreeBSD-ssh \
            ${add_packages} && \
    pkg clean -y && \
    pkg delete -fy pkg && \
    rm -Rf /var/cache/pkg /var/db/pkg/repos

RUN mkdir /boot/efi

# setup user
RUN pw useradd -n freebsd -m -u 1001 -g staff -G wheel \
        -d /home/freebsd -s /bin/sh -w no && \
    mkdir -p /home/freebsd/.ssh && \
    chown -R freebsd:wheel /home/freebsd/.ssh

# setup system settings
RUN printf '/dev/gpt/efiboot0\t/boot/efi\tmsdosfs\trw\t2\t2' > /etc/fstab && \
    echo 'security.mac.do.rules="gid=0>uid=0,gid=0,+gid=*"' >> /etc/sysctl.conf

ADD fwcfg.sh /etc/rc.d/fwcfg

RUN chmod 555 /etc/rc.d/fwcfg

#
# Build espadm
#
FROM ${BASE_IMAGE} as espadm

RUN pkg install -y go

ADD espadm /usr/src/espadm

WORKDIR /usr/src/espadm

RUN CGO_ENABLED=0 GOFLAGS=-mod=vendor GOTOOLCHAIN=local \
    go build -trimpath -ldflags='-s -w' -o /espadm .

#
# Build incremental VM root filesystem.
#
FROM ${BASE_IMAGE} as builder

COPY --from=rootfs / /disk1

# Build a list of paths installed by packages
RUN cd /disk1 && \
    pkg info -la | \
        awk '/^[[:space:]]/ { gsub(/^[[:space:]]*/, ""); print $0; gsub(/[^\/]*$/, ""); print $0 }' | \
        sort -u | \
        xargs -d '\n' -n 100 sh -euc 'for p in "$@"; do \
            if [ "$p" = "/" ]; then echo "."; \
            elif [ -L ".${p%/}" ] || [ -e ".${p%/}" ]; then echo ".${p%/}"; \
            fi; done' _ > /.installed_paths

# create spec for "deleted paths" which we can take from /
RUN xargs -d '\n' -n 100 bsdtar -C /disk1 -cnf - --format mtree -- \
        < /.installed_paths > /disk1.deleted.mtree~ && \
    mtree -C -R nlink < /disk1.deleted.mtree~ > /disk1.deleted.mtree

# find installed directories
RUN cd /disk1 && \
    xargs -d '\n' -n 100 sh -euc 'find "$@" -maxdepth 0 -type d' _ \
        < /.installed_paths > /.installed_directories

# delete installed files
RUN cd /disk1 && \
    xargs -d '\n' -n 100 sh -euc 'find "$@" -maxdepth 0 -not -type d -delete' _ \
        < /.installed_paths

# prune empty directories
RUN cd /disk1 && \
    xargs -d '\n' -n 100 sh -euc 'find "$@" -maxdepth 0 -type d -empty -delete' _ \
        < /.installed_directories

# create spec for what is left
RUN mtree -c -p /disk1 | mtree -C -R nlink > /disk1.mtree

#
# Build final runtime image
#
FROM ${BASE_IMAGE}

RUN pkg install -y \
    FreeBSD-bhyve \
    FreeBSD-acpi \
    FreeBSD-pf \
    FreeBSD-ssh \
    FreeBSD-zstd \
    FreeBSD-mtree \
    FreeBSD-utilities \
    FreeBSD-ssh \
    swtpm \
    tpm2-tools \
    e2fsprogs \
    bhyve-firmware \
    edk2-bhyve \
    grub2-bhyve && \
    pkg clean -y && \
    pkg delete -fy pkg && \
    rm -Rf /var/cache/pkg /var/db/pkg/repos

COPY --from=espadm /espadm /sbin/

RUN mkdir -p /vm

COPY --from=bootfs /boot/efi /vm/disk0
COPY --from=builder /disk1 /vm/disk1
COPY --from=builder /disk1.deleted.mtree /vm/disk1.deleted.mtree
COPY --from=builder /disk1.mtree /vm/disk1.mtree

ADD run.sh /run.sh

RUN chmod +x /run.sh

CMD /run.sh
