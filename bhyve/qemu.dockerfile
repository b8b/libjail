ARG BASE_IMAGE=docker.io/ubuntu:26.04

#
# Build espadm
#
FROM ${BASE_IMAGE} as espadm

RUN apt-get update && \
    apt-get install -y --no-install-recommends golang-go

ADD espadm /usr/src/espadm

WORKDIR /usr/src/espadm

RUN CGO_ENABLED=0 GOFLAGS=-mod=vendor GOTOOLCHAIN=local \
    go build -trimpath -ldflags='-s -w' -o /espadm .

#
# Build qemu image
#
FROM ${BASE_IMAGE}

RUN apt-get update && \
    apt-get install -y --no-install-recommends qemu-system-x86 ovmf-generic \
        qemu-utils gdisk e2fsprogs makefs mtree-netbsd libarchive-tools \
        openssh-client swtpm tpm2-tools age \
        procps iproute2 && \
    rm -Rf /var/lib/apt/lists/*

COPY --from=espadm /espadm /sbin/

ADD scripts-common/tpm2-secrets-encrypt.sh /tpm2-secrets-encrypt.sh
ADD /scripts-linux-qemu/ /

RUN chmod +x run*.sh

