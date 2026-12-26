# Local ACT4 image for the OPENPIF gate.
#
# The published ghcr.io/riscv/act4 image is a runtime-only image: it has the
# RISC-V toolchain and Sail but no host C compiler, which the UDB Ruby gem
# needs (prism native extension).  apt over the site proxy only works via
# https, so the Ubuntu sources are rewritten first.
FROM ghcr.io/riscv/act4:4.1.0
USER root
ARG HTTPS_PROXY
ARG HTTP_PROXY
RUN sed -i 's|http://archive.ubuntu.com|https://archive.ubuntu.com|g; s|http://security.ubuntu.com|https://security.ubuntu.com|g' /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get update -qq \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gcc g++ libc6-dev make \
    && rm -rf /var/lib/apt/lists/*
