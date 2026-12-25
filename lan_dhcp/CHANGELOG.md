# Changelog

## 1.1.8

- [Release notes](https://github.com/lipkau/lan-dhcp/releases/tag/v1.1.8)

## 1.1.7

- Wait for the interface's IPv4 address after a power cut (#24)

## 1.1.6

- Update golang:1.27.5-alpine docker digest to 8a75a68 (#20)

## 1.1.5

- Update alpine docker tag to v3.25.1 (#19)

## 1.1.4

- Update golang:1.27.5-alpine docker digest to 5f45016 (#18)

## 1.1.3

- Update golang:1.27.5-alpine docker digest to 116c17d (#17)

## 1.1.2

- Update golang docker tag to v1.27.5 (#15)

## 1.1.1

- Update alpine docker tag to v3.25.0 (#14)

## 1.1.0

- Shows the serving interface and active leases on a read-only Home Assistant Ingress page for administrators.

## 1.0.2

- Confines LAN DHCP with AppArmor. The Home Assistant app blocks external hooks and writes outside its lease files.

## 1.0.1

- Drops expired leases before merging a lease seed. An expired lease for the same MAC or address no longer
  keeps a seed entry out, so a returning server learns every address another server handed out.

## 1.0.0

- dnsmasq 2.93, built from the upstream release tarball.
- Reads `dnsmasq.conf` from the app config folder and serves the interface in the `interface` option.
- Merges a lease seed from the config folder on start, for taking over from another DHCP server.
- Refuses to start on an interface without an IPv4 address or on loopback.
