# dnsmasq built from the upstream release tarball. The image holds no configuration: ../README.md
# describes the /config and /data contract.
# renovate: datasource=custom.dnsmasq depName=dnsmasq
ARG DNSMASQ_VERSION=2.93

FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS build
ARG DNSMASQ_VERSION
# bld/get-version needs GNU sort to read the version from the tarball's VERSION file.
RUN apk add --no-cache build-base coreutils gpg gpgv linux-headers
WORKDIR /src
# The only key trusted to sign a release: dnsmasq's author, D6EACBD6EE46B834248D111215CDDA6AE19135A2.
COPY dnsmasq-signing-key.asc /tmp/
RUN wget -q -O dnsmasq.tar.gz "https://thekelleys.org.uk/dnsmasq/dnsmasq-${DNSMASQ_VERSION}.tar.gz" \
  && wget -q -O dnsmasq.tar.gz.asc "https://thekelleys.org.uk/dnsmasq/dnsmasq-${DNSMASQ_VERSION}.tar.gz.asc" \
  && gpg --dearmor -o /tmp/dnsmasq-signing-key.gpg /tmp/dnsmasq-signing-key.asc \
  && gpgv --keyring /tmp/dnsmasq-signing-key.gpg dnsmasq.tar.gz.asc dnsmasq.tar.gz \
  && tar -xzf dnsmasq.tar.gz --strip-components=1 \
  && make -j"$(nproc)" \
  && strip src/dnsmasq \
  && src/dnsmasq --version | grep -q "^Dnsmasq version ${DNSMASQ_VERSION} "

FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS status
WORKDIR /status
COPY status/ .
ARG TARGETOS TARGETARCH
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
  go build -trimpath -ldflags="-s -w" -o /out/lan-dhcp-status .

FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
ARG DNSMASQ_VERSION
LABEL org.opencontainers.image.title="lan-dhcp" \
  org.opencontainers.image.description="dnsmasq ${DNSMASQ_VERSION} DHCPv4 server and lease DNS, configured from /config" \
  org.opencontainers.image.url="https://github.com/lipkau/lan-dhcp" \
  org.opencontainers.image.source="https://github.com/lipkau/lan-dhcp" \
  org.opencontainers.image.vendor="Oliver Lipkau"
RUN apk add --no-cache su-exec \
  && addgroup -S lan-dhcp-status \
  && adduser -S -D -H -G lan-dhcp-status -s /sbin/nologin lan-dhcp-status

COPY --from=build /src/src/dnsmasq /usr/sbin/dnsmasq
COPY --from=status /out/lan-dhcp-status /usr/local/bin/lan-dhcp-status
COPY --chmod=0755 entrypoint.sh /usr/local/bin/lan-dhcp
# Starts as root on purpose: dnsmasq binds UDP 67 and opens the lease file, then drops to nobody.
ENTRYPOINT ["/usr/local/bin/lan-dhcp"]
