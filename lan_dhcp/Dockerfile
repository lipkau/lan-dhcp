# dnsmasq built from the upstream release tarball. The image holds no configuration: ../README.md
# describes the /config and /data contract. Bump DNSMASQ_VERSION and DNSMASQ_SHA256 together.
ARG DNSMASQ_VERSION=2.93
ARG DNSMASQ_SHA256=cc967771abdafeb43d10db18932d6b59fd4bed2c69c22acf8cb96aff6920d55f

FROM alpine:3.25.0@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc AS build
ARG DNSMASQ_VERSION
ARG DNSMASQ_SHA256
# bld/get-version needs GNU sort to read the version from the tarball's VERSION file.
RUN apk add --no-cache build-base coreutils linux-headers
WORKDIR /src
RUN wget -q -O dnsmasq.tar.gz "https://thekelleys.org.uk/dnsmasq/dnsmasq-${DNSMASQ_VERSION}.tar.gz" \
  && echo "${DNSMASQ_SHA256}  dnsmasq.tar.gz" | sha256sum -c - \
  && tar -xzf dnsmasq.tar.gz --strip-components=1 \
  && make -j"$(nproc)" \
  && strip src/dnsmasq \
  && src/dnsmasq --version | grep -q "^Dnsmasq version ${DNSMASQ_VERSION} "

FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:373193bcdbf03ded14f4fce730caddd5fd877bebf719d7829c50a75589e45c8d AS status
WORKDIR /status
COPY status/ .
ARG TARGETOS TARGETARCH
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
  go build -trimpath -ldflags="-s -w" -o /out/lan-dhcp-status .

FROM alpine:3.25.0@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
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
