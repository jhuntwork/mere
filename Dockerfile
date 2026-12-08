# Build a Mere root without using any of the bootstrap image's /etc defaults.
FROM alpine:3.23 AS bootstrap

ARG VERSION
ARG TARGETARCH

RUN set -eu; \
    case "$TARGETARCH" in amd64) arch=x86_64;; arm64) arch=aarch64;; *) exit 2;; esac; \
    base="https://github.com/jhuntwork/mere/releases/download/v$VERSION"; \
    asset="mere-$VERSION-linux-$arch"; \
    cd /tmp; \
    wget -q "$base/$asset"; \
    wget -q "$base/SHA256SUMS"; \
    awk -v name="$asset" '$2 == name {print; n++} END {if (n != 1) exit 1}' SHA256SUMS > selected.sha256; \
    sha256sum -c selected.sha256; \
    install -m 755 "$asset" /usr/local/bin/mere; \
    mere --root /image store init; \
    mere --root /image install -p system busybox ca-certs; \
    rm -rf /image/mere/cache/packages /image/mere/cache/repos

FROM scratch

COPY --from=bootstrap /image/mere/ /mere/
COPY --from=bootstrap /image/etc/ /etc/
COPY --from=bootstrap /usr/local/bin/mere /usr/local/bin/mere

RUN ["/mere/profiles/system/current/bin/busybox", "sh", "-ec", "\
  BB=/mere/profiles/system/current/bin/busybox; \
  $BB mkdir -p /tmp /usr; $BB chmod 1777 /tmp; \
  for dir in bin lib sbin; do $BB ln -s /mere/profiles/system/current/$dir /$dir; done; \
  for dir in bin include lib libexec sbin share; do $BB ln -s /mere/profiles/system/current/usr/$dir /usr/$dir; done"]

CMD ["/bin/sh"]
