FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
ARG UBUNTU_PORTS_MIRROR=https://ports.ubuntu.com/ubuntu-ports
COPY ubuntu.sources /etc/apt/sources.list.d/
RUN sed -i "s|https://ports.ubuntu.com/ubuntu-ports/|http://${UBUNTU_PORTS_MIRROR#*://}/|g" /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get -o Acquire::Retries=3 update \
    && apt-get -o Acquire::Retries=3 install -y --no-install-recommends ca-certificates \
    && sed -i "s|^URIs: .*|URIs: ${UBUNTU_PORTS_MIRROR}/|" /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get -o Acquire::Retries=3 -o Acquire::https::Timeout=30 update \
    && apt-get -o Acquire::Retries=3 -o Acquire::https::Timeout=30 install -y --no-install-recommends \
        build-essential bc bison flex libelf-dev libssl-dev libncurses-dev \
        rsync git python3 xz-utils cpio kmod util-linux procps file gdb-multiarch qemu-system-arm \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /kernel
CMD ["sleep", "infinity"]
