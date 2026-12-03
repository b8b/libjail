#!/bin/sh
set -eu

cp /etc/apt/sources.list.d/ubuntu.sources \
    /etc/apt/sources.list.d/ubuntu.sources.bak
sed -e 's|http://|http://10.0.3.1:5001/apt/|' \
    -e '/http:/s|/ubuntu||' -e '/http:/s|/$||' \
    /etc/apt/sources.list.d/ubuntu.sources.bak > \
    /etc/apt/sources.list.d/ubuntu.sources

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y \
    linux-image-virtual udev busybox \
    mmdebstrap tar zstd libarchive-tools e2fsprogs dosfstools \
    podman zfsutils-linux udev gdisk ca-certificates jq

mmdebstrap --variant=apt --format=tar\
    "$(sed -ne '/^UBUNTU_CODENAME=/s/^UBUNTU_CODENAME=//p' /etc/os-release | sed -e 's/^"//' -e 's/"$//')" \
    ubuntu-minimal.tar.zst /etc/apt/sources.list.d/ubuntu.sources

rel_data="$(bsdtar -xOf ubuntu-minimal.tar.zst ./usr/lib/os-release)"
version_id="$(echo "$rel_data" | sed -ne '/^VERSION_ID=/s/^VERSION_ID=//p' | sed -e 's/^"//' -e 's/"$//')"
pretty_name="$(echo "$rel_data" | sed -ne '/^PRETTY_NAME=/s/^PRETTY_NAME=//p' | sed -e 's/^"//' -e 's/"$//')"

podman import -c "CMD /bin/bash" ubuntu-minimal.tar.zst ubuntu-minimal:"$version_id"
