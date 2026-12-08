ARG BASE_IMAGE=docker.io/mere/base:latest
FROM ${BASE_IMAGE}

RUN mere install -p system cmake curl git llvm make mimalloc-dev musl-dev jq zig=0.16.0 && \
    rm -rf /mere/cache/packages/* /mere/cache/repos/*
