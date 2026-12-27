#!/bin/sh
# Run the entrypoint and a DHCP exchange against an image built from this repository.
#   tests/run.sh <image> [apparmor-profile]
set -eu

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "usage: $0 <image> [apparmor-profile]" >&2; exit 2; }
image=$1
profile=${2:-}
tests=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
network=lan-dhcp-test-$$
server=lan-dhcp-test-server-$$
host=lan-dhcp-test-host-$$
failed=0

# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    docker rm -f "$server" "$host" >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

pass() { echo "ok      $1"; }
fail() { echo "FAIL    $1"; sed 's/^/          /' "$work/out"; failed=1; }

# expect <0|1> <expected output> <description> <docker run arguments...>
expect() {
    want=$1 text=$2 name=$3
    shift 3
    if [ -n "$profile" ]; then
        set -- --security-opt "apparmor=$profile" --security-opt seccomp=unconfined "$@"
    fi
    if docker run --rm "$@" "$image" >"$work/out" 2>&1; then got=0; else got=1; fi
    if [ "$got" = "$want" ] && grep -qF -- "$text" "$work/out"; then pass "$name"; else fail "$name"; fi
}

config="type=bind,src=$tests/config,dst=/config,readonly"
mkdir -p "$work/empty" "$work/options"
printf '{"interface":"eth0"}\n' >"$work/options/options.json"

expect 0 "syntax check OK" "config passes with LAN_INTERFACE" \
    --mount "$config" -e DNSMASQ_TEST_ONLY=1 -e LAN_INTERFACE=eth0
expect 0 "syntax check OK" "interface from /data/options.json" \
    --mount "$config" --mount "type=bind,src=$work/options,dst=/data" -e DNSMASQ_TEST_ONLY=1
expect 1 "no LAN interface" "fails without an interface" \
    --mount "$config" -e DNSMASQ_TEST_ONLY=1
expect 1 "invalid interface name" "rejects an unsafe interface name" \
    --mount "$config" -e DNSMASQ_TEST_ONLY=1 -e 'LAN_INTERFACE=eth0 --port=53'
expect 1 "/config/dnsmasq.conf is missing" "fails without dnsmasq.conf" \
    --mount "type=bind,src=$work/empty,dst=/config,readonly" -e LAN_INTERFACE=eth0
expect 1 "failed dnsmasq --test" "fails on an invalid config" \
    --mount "type=bind,src=$tests/broken,dst=/config,readonly" -e LAN_INTERFACE=eth0
expect 1 "/data is missing" "fails without /data" \
    --mount "$config" -e LAN_INTERFACE=eth0
expect 1 "lease file" "fails with a read-only /data" \
    --mount "$config" --mount "type=bind,src=$work/empty,dst=/data,readonly" -e LAN_INTERFACE=eth0
expect 1 "loopback" "refuses the loopback interface" \
    --mount "$config" --mount "type=bind,src=$work/empty,dst=/data" -e LAN_INTERFACE=lo
expect 1 "does not exist" "fails on a missing interface" \
    --mount "$config" --mount "type=bind,src=$work/empty,dst=/data" -e LAN_INTERFACE=end0

docker network create --subnet 172.31.250.0/24 --gateway 172.31.250.1 "$network" >/dev/null

# A host whose interface gets its address late, as after a power cut: $host owns the network
# namespace, so the test can take the address away and give it back.
wait_for_log() {
    for _ in $(seq 20); do
        docker logs "$server" >"$work/out" 2>&1
        ! grep -qF -- "$1" "$work/out" || return 0
        sleep 1
    done
    return 1
}
# Start $server in the network namespace of $host.
start_on_host() {
    set --
    if [ -n "$profile" ]; then set -- --security-opt "apparmor=$profile" --security-opt seccomp=unconfined; fi
    docker run -d --name "$server" --network "container:$host" --cap-add NET_ADMIN --cap-add NET_RAW --read-only \
        "$@" --mount "$config" --tmpfs /data:mode=755 -e LAN_INTERFACE=eth0 "$image" >/dev/null
}
start_without_address() {
    start_on_host
    wait_for_log "waiting up to 5 minutes"
}
wait_for_server_check() {
    for _ in $(seq 20); do
        ! docker top "$server" -eo pid,args 2>/dev/null | grep -qF "dhcp-servers eth0" || return 0
        sleep 0.2
    done
    return 1
}
# Docker kills a container that ignores the stop request, which gives exit code 137.
stops_cleanly() {
    docker stop "$server" >/dev/null
    docker logs "$server" >"$work/out" 2>&1
    code=$(docker inspect --format '{{.State.ExitCode}}' "$server")
    echo "exit code $code" >>"$work/out"
    [ "$code" = 0 ]
}
docker run -d --name "$host" --network "$network" --ip 172.31.250.3 --cap-add NET_ADMIN --entrypoint sleep \
    "$image" 300 >/dev/null
docker exec "$host" ip addr flush dev eth0
if start_without_address && stops_cleanly; then
    pass "stops cleanly while it waits for an address"
else
    fail "stops cleanly while it waits for an address"
fi
docker rm -f "$server" >/dev/null
if start_without_address && docker exec "$host" ip addr add 172.31.250.3/24 dev eth0 &&
    wait_for_log "serving eth0 (172.31.250.3/24 )" && wait_for_log "sockets bound exclusively"; then
    pass "starts once the interface has an address"
else
    fail "starts once the interface has an address"
fi
if stops_cleanly; then pass "stops cleanly while it serves"; else fail "stops cleanly while it serves"; fi
docker rm -f "$server" >/dev/null
start_on_host
if wait_for_server_check && stops_cleanly && ! grep -qF "serving eth0" "$work/out"; then
    pass "stops cleanly while it checks for other DHCP servers"
else
    fail "stops cleanly while it checks for other DHCP servers"
fi
docker rm -f "$server" "$host" >/dev/null

# A DHCP exchange on a private Docker network: the server leases an address to a client,
# writes the lease to /data, and runs as nobody after binding, with a read-only root filesystem.
mkdir -p "$work/data"
chmod 777 "$work/data"
# A live lease that the seed must not override (tests/config/dnsmasq.leases.seed also lists
# 172.31.250.121 for another MAC and an expired entry), and an expired lease on the address the
# seed gives 00:00:5e:00:53:01, which must not block that entry. The last line is cut short, as after
# a power cut, and must not garble the seed entries added below it.
# Let the container create the fixture as root, like the app creates a real lease file.
printf '4102444800 00:00:5e:00:53:02 172.31.250.121 existing *\n1000 00:00:5e:00:53:05 172.31.250.120 stale *\n4102444800 00:00:5e:00:53:06 172.31.250.127 cut' |
    docker run --rm -i --mount "type=bind,src=$work/data,dst=/data" --entrypoint tee \
        "$image" /data/dnsmasq.leases >/dev/null
set --
if [ -n "$profile" ]; then set -- --security-opt "apparmor=$profile" --security-opt seccomp=unconfined; fi
docker run -d --name "$server" --network "$network" --ip 172.31.250.2 \
    --cap-add NET_ADMIN --cap-add NET_RAW --read-only "$@" \
    --mount "$config" --mount "type=bind,src=$work/data,dst=/data" -e LAN_INTERFACE=eth0 \
    "$image" >/dev/null
for _ in $(seq 20); do
    docker logs "$server" 2>&1 | grep -q "sockets bound exclusively" && break
    if [ "$(docker inspect --format '{{.State.Running}}' "$server")" = false ]; then
        docker logs "$server" >&2
        exit 1
    fi
    sleep 1
done
if docker run --rm --network "$network" --mac-address 02:00:00:00:00:02 --entrypoint udhcpc \
    "$image" -i eth0 -n -q -f -t 5 -s /bin/true >"$work/out" 2>&1 &&
    grep -q "lease of 172\.31\.250\.1[0-4][0-9] obtained" "$work/out"; then
    pass "leases a short-pool address to a randomized MAC"
else
    fail "leases a short-pool address to a randomized MAC"
fi
if docker run --rm --network "$network" --mac-address 02:00:00:00:00:01 --entrypoint udhcpc \
    "$image" -i eth0 -n -q -f -t 5 -s /bin/true >"$work/out" 2>&1 &&
    grep -q "lease of 172\.31\.250\.1[5-9][0-9] obtained" "$work/out"; then
    pass "leases a long-pool address to a MAC exception"
else
    fail "leases a long-pool address to a MAC exception"
fi
if docker run --rm --network "$network" --entrypoint nslookup "$image" \
    -type=A existing.home.arpa 172.31.250.2:5300 >"$work/out" 2>&1 &&
    grep -qF "172.31.250.121" "$work/out"; then
    pass "resolves a leased hostname"
else
    fail "resolves a leased hostname"
fi
docker exec "$server" cat /data/dnsmasq.leases >"$work/out" 2>&1 || true
if grep -q "02:00:00:00:00:02" "$work/out"; then pass "writes the lease file"; else fail "writes the lease file"; fi
if grep -q "00:00:5e:00:53:01 172.31.250.120" "$work/out" && grep -q "00:00:5e:00:53:02 172.31.250.121" "$work/out" &&
    ! grep -qE "00:00:5e:00:53:0[3456]" "$work/out" &&
    docker logs "$server" 2>&1 | grep -q "merged 4 leases from /config/dnsmasq.leases.seed, dropped 1 expired"; then
    pass "drops expired leases and merges only new, unexpired seed leases"
else
    fail "drops expired leases and merges only new, unexpired seed leases"
fi
# dnsmasq has rewritten the file for the clients above, so these are the leases it holds.
if grep -qF "4102444800 00:00:5e:00:53:0a 172.31.250.123 uppercase-mac *" "$work/out" &&
    grep -qF "4102444800 00:00:5e:00:53:0b 172.31.250.124 no-client-id *" "$work/out" &&
    grep -qF "0 00:00:5e:00:53:0c 172.31.250.125 never-expires *" "$work/out"; then
    pass "keeps seed leases with an uppercase MAC, no client ID or no expiry"
else
    fail "keeps seed leases with an uppercase MAC, no client ID or no expiry"
fi
docker logs "$server" >"$work/out" 2>&1
if grep -q "skipped line 2 of .*: another MAC address already has a lease for 172\.31\.250\.121" "$work/out" &&
    grep -q "skipped line 7 of .*: expected 3 to 5 fields, found 7" "$work/out" &&
    grep -q "dropped 1 incomplete lines from the lease file" "$work/out" &&
    grep -q "WARNING: skipped 2 lines of /config/dnsmasq.leases.seed" "$work/out"; then
    pass "reports the seed and lease lines it skips"
else
    fail "reports the seed and lease lines it skips"
fi
if docker top "$server" -eo pid,uid,args >"$work/out" 2>&1 &&
    grep -Eq '^[[:space:]]*[0-9]+[[:space:]]+65534[[:space:]]+dnsmasq ' "$work/out"; then
    pass "drops privileges"
else
    fail "drops privileges"
fi
docker logs "$server" >"$work/out" 2>&1
if grep -qF "no other DHCP server answered on eth0" "$work/out"; then
    pass "finds no other DHCP server"
else
    fail "finds no other DHCP server"
fi
docker exec "$server" cat /data/dnsmasq.leases >"$work/leases-before"
set --
if [ -n "$profile" ]; then set -- --security-opt "apparmor=$profile" --security-opt seccomp=unconfined; fi
docker run -d --name "$host" --network "$network" --cap-add NET_ADMIN --cap-add NET_RAW --read-only "$@" \
    --mount "$config" --tmpfs /data:mode=755 -e LAN_INTERFACE=eth0 "$image" >/dev/null
for _ in $(seq 20); do
    docker logs "$host" >"$work/out" 2>&1
    ! grep -qF "sockets bound exclusively" "$work/out" || break
    sleep 1
done
if grep -qF "another DHCP server answers on this network: 172.31.250.2;" "$work/out" &&
    grep -qF "sockets bound exclusively" "$work/out" &&
    docker exec "$server" cat /data/dnsmasq.leases | cmp - "$work/leases-before"; then
    pass "warns about another DHCP server, takes no lease from it, and starts"
else
    fail "warns about another DHCP server, takes no lease from it, and starts"
fi
# The hourly check runs beside a dnsmasq that also answers it. Its first round starts at once.
if docker top "$server" -eo pid,args | grep -qF "watch-servers eth0"; then
    docker exec "$server" timeout 12 /usr/local/bin/lan-dhcp-status watch-servers eth0 >"$work/out" 2>&1 || true
else
    docker top "$server" -eo pid,args >"$work/out"
fi
docker logs "$server" 2>&1 | grep -F "DHCPOFFER(eth0)" >>"$work/out" || true
if grep -qF "$(docker exec "$server" cat /sys/class/net/eth0/address)" "$work/out" &&
    grep -qE "WARNING: another DHCP server answers on this network: 172\.31\.250\.[0-9]+;" "$work/out" &&
    ! grep -qF "172.31.250.2;" "$work/out"; then
    pass "keeps looking for other DHCP servers and ignores its own answer"
else
    fail "keeps looking for other DHCP servers and ignores its own answer"
fi
docker rm -f "$host" >/dev/null
if [ -n "$profile" ]; then
    server_pid=$(docker inspect --format '{{.State.Pid}}' "$server")
    label=$(sudo cat "/proc/$server_pid/attr/apparmor/current" 2>&1) || true
    printf '%s\n' "$label" >"$work/out"
    if [ "$label" = "$profile//dnsmasq (enforce)" ]; then
        pass "runs dnsmasq under its enforced child profile"
    else
        fail "runs dnsmasq under its enforced child profile"
    fi
    if docker exec "$server" touch /data/lan-dhcp-test-blocked >"$work/out" 2>&1 ||
        ! grep -qF "Permission denied" "$work/out"; then
        fail "blocks a write outside the lease files"
    else
        pass "blocks a write outside the lease files"
    fi
fi
if [ "$failed" = 1 ]; then
    echo "server log:"
    docker logs "$server" 2>&1 | sed 's/^/          /'
fi

exit "$failed"
