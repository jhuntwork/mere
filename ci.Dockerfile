ARG BASE_IMAGE=docker.io/mere/base:latest
FROM ${BASE_IMAGE}

RUN mere install cmake curl git llvm make mimalloc-dev musl-dev jq zig=0.17.1 && \
    rm -rf /mere/cache/packages/* /mere/cache/repos/*
