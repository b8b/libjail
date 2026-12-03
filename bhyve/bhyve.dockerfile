ARG BASE_IMAGE=freebsd-runtime

#
# Build espadm
#
FROM ${BASE_IMAGE} as builder

RUN pkg install -y FreeBSD-bootloader go

ADD espadm /usr/src/espadm

WORKDIR /usr/src/espadm

RUN CGO_ENABLED=0 GOFLAGS=-mod=vendor GOTOOLCHAIN=local \
    go build -trimpath -ldflags='-s -w' -o /espadm .

#
# Build bhyve runtime image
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
    FreeBSD-vi \
    swtpm \
    tpm2-tools \
    age \
    e2fsprogs \
    socat \
    qemu-tools \
    bhyve-firmware \
    edk2-bhyve \
    grub2-bhyve && \
    pkg clean -y && \
    pkg delete -fy pkg && \
    rm -Rf /var/cache/pkg /var/db/pkg/repos

COPY --from=builder /espadm /sbin/
COPY --from=builder /boot/userboot.so /boot/

ADD scripts-common/tpm2-secrets-encrypt.sh /tpm2-secrets-encrypt.sh
ADD /scripts-freebsd-bhyve/ /

RUN chmod +x run*.sh
