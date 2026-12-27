#!/bin/sh
# Start dnsmasq from /config/dnsmasq.conf on one LAN interface, with leases in /data.
# The same contract applies under Home Assistant and Docker; README.md describes it.
#   LAN_INTERFACE        interface to serve; else the `interface` option in /data/options.json
#   DNSMASQ_TEST_ONLY=1  stop after `dnsmasq --test`
# A lease seed (/config/dnsmasq.leases.seed or /data/dnsmasq.leases.seed) is merged into the
# lease file on start: expired leases are dropped, then seed entries whose MAC and address no
# live lease holds are added.
set -eu

config=/config/dnsmasq.conf
data=/data
options=$data/options.json
leases=$data/dnsmasq.leases

die() {
    echo "lan-dhcp: $*" >&2
    exit 1
}

[ $# -eq 0 ] || die "takes no arguments; put dnsmasq options in $config"

[ -f "$config" ] || die "$config is missing: mount the config directory at /config"
[ -r "$config" ] || die "$config is not readable"

interface=${LAN_INTERFACE:-}
if [ -z "$interface" ] && [ -f "$options" ]; then
    # Supervisor writes the validated options as one JSON object; the check below rejects anything
    # that is not a plain interface name, so no JSON escapes need handling.
    interface=$(sed -n 's/.*"interface"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$options" | head -n 1)
fi

# Linux interface names have at most 15 characters.
case $interface in
    '') die "no LAN interface: set LAN_INTERFACE, or the app option interface under Home Assistant" ;;
    . | .. | *[!A-Za-z0-9_.-]*) die "invalid interface name: $interface" ;;
esac
[ ${#interface} -le 15 ] || die "interface name longer than 15 characters: $interface"

dnsmasq --test --conf-file="$config" --interface="$interface" ||
    die "$config failed dnsmasq --test"

[ "${DNSMASQ_TEST_ONLY:-}" != 1 ] || exit 0

# dnsmasq itself fails loudly when it cannot write the lease file.
[ -d "$data" ] || die "$data is missing: mount a writable directory there for $leases"
[ -e "/sys/class/net/$interface" ] || die "interface $interface does not exist on this host"
[ "$interface" != lo ] || die "refusing to serve the loopback interface"

# After a power cut this host can be up before the switch it is plugged into, and NetworkManager
# sets even a static address only once the link is up. Exiting at once would leave the network
# without DHCP until someone starts the server by hand.
ipv4_addresses() {
    ip -4 -o addr show dev "$interface" | awk '{print $4}' | tr '\n' ' '
}
addresses=$(ipv4_addresses)
if [ -z "$addresses" ]; then
    echo "lan-dhcp: interface $interface has no IPv4 address yet; waiting up to 5 minutes for one"
    # As PID 1, the shell ignores a stop request unless it traps the signal.
    trap 'exit 0' TERM INT
    waited=0
    while [ -z "$addresses" ] && [ "$waited" -lt 300 ]; do
        sleep 2
        waited=$((waited + 2))
        addresses=$(ipv4_addresses)
    done
    trap - TERM INT
fi
[ -n "$addresses" ] || die "interface $interface still has no IPv4 address after 5 minutes"

# Two DHCP servers give devices conflicting addresses. This only warns: a router or a stray device
# that answers must not be able to keep this server from starting.
if ! others=$(/usr/local/bin/lan-dhcp-status dhcp-servers "$interface"); then
    echo "lan-dhcp: WARNING: could not check for other DHCP servers"
elif [ -z "$others" ]; then
    echo "lan-dhcp: no other DHCP server answered on $interface"
fi
for other in $others; do
    echo "lan-dhcp: WARNING: another DHCP server answers on this network: $other; turn one of them off"
done

# Merge lease seeds, for example the old DHCP server's leases at a cutover or a fresh export
# at a failover. Expired leases are dropped first: dnsmasq prunes them on start anyway, and a
# stale entry must not hide a seed entry for the same MAC or address. Then seed entries that have
# not expired are added if no live lease holds their MAC or address, so a seed never overrides a
# lease dnsmasq handed out itself. A missing seed entry frees an address its client still uses, so
# take every line whose expiry, MAC and address are clear, and report the others. A bad line must
# not keep the network without DHCP.
touch "$leases" || die "cannot create lease file $leases"
for seed in /config/dnsmasq.leases.seed "$data/dnsmasq.leases.seed"; do
    [ -f "$seed" ] || continue
    awk -v now="$(date +%s)" -v out="$leases.merge" -v seed="$seed" '
        function skip(reason) {
            if (++skipped <= 20) printf "lan-dhcp: skipped line %d of %s: %s\n", FNR, seed, reason
        }
        FILENAME == ARGV[1] {
            # A power cut can cut the last line short. dnsmasq would fill it from the seed entries
            # added below it, and lose them all.
            if (NF != ($1 == "duid" ? 2 : $1 ~ /^(vendorclass|agent-info)$/ ? 3 : 5)) { incomplete++; next }
            if (NF == 5 && $1 ~ /^[0-9]+$/ && $1 != 0 && $1 <= now) { expired++; next }
            if (NF == 5) { mac[$2] = 1; ip[$3] = $2 }
            print > out
            next
        }
        { sub(/\r$/, "") }
        # A copied lease file can hold dnsmasq records that are not leases.
        NF == 0 || /^[[:space:]]*#/ || $1 ~ /^(duid|vendorclass|agent-info)$/ { next }
        NF < 3 || NF > 5 { skip("expected 3 to 5 fields, found " NF); next }
        # Longer numbers overflow in dnsmasq. Expiry 0 is a lease that never expires.
        $1 !~ /^[0-9]+$/ || length($1) > 18 { skip("invalid expiry"); next }
        $1 != 0 && $1 <= now { stale++; next }
        {
            hw = tolower($2)
            if (hw !~ /^[0-9a-f][0-9a-f](:[0-9a-f][0-9a-f])+$/ || length(hw) != 17) {
                skip("invalid MAC address"); next
            }
            octets = split($3, octet, ".")
            for (i = 1; i <= octets; i++)
                if (octet[i] !~ /^(0|[1-9][0-9]?[0-9]?)$/ || octet[i] > 255) octets = 0
            if (octets != 4) { skip("invalid IPv4 address"); next }

            if ($3 in ip) {
                if (ip[$3] != hw) skip("another MAC address already has a lease for " $3)
                next
            }
            if (hw in mac) { skip("its MAC address already has a lease, but not for " $3); next }

            # dnsmasq reads fields, not lines: one that is missing or too long would garble the
            # next lease. It accepts * for an unknown name or client ID.
            name = $4 ~ /^[A-Za-z0-9][A-Za-z0-9_.-]*$/ && length($4) <= 255 ? $4 : "*"
            id = $5 ~ /^[0-9A-Fa-f:]+$/ && length($5) <= 764 ? $5 : "*"
            print $1, hw, $3, name, id > out
            mac[hw] = 1; ip[$3] = hw; added++
        }
        END {
            printf "" > out
            printf "lan-dhcp: merged %d leases from %s, dropped %d expired\n", added, seed, expired
            if (incomplete) printf "lan-dhcp: dropped %d incomplete lines from the lease file\n", incomplete
            if (stale) printf "lan-dhcp: ignored %d expired entries in %s\n", stale, seed
            if (skipped) {
                printf "lan-dhcp: WARNING: skipped %d lines of %s; ", skipped, seed
                print "their addresses can be given to other devices"
            }
        }
    ' "$leases" "$seed" || die "cannot merge lease seed $seed"
    mv "$leases.merge" "$leases" || die "cannot replace lease file $leases"
done

# Another DHCP server can appear while this one runs, for example when a router update turns the
# router's own server back on. Look for one every hour and log it, without the Supervisor credentials.
watch_servers() {
    exec env -i /usr/local/bin/lan-dhcp-status watch-servers "$interface"
}

# The web page is optional for DHCP, and the standalone NAS container has no Supervisor.
# The page reads the watcher's results from the pipe.
if [ -n "${SUPERVISOR_SOCKET:-}${SUPERVISOR_TOKEN:-}" ]; then
    watch_servers | (
        port=$(/usr/local/bin/lan-dhcp-status ingress-port) || exit 1
        # Pass a read-only lease descriptor and strip the Supervisor credentials.
        exec env -i /sbin/su-exec lan-dhcp-status:lan-dhcp-status /usr/local/bin/lan-dhcp-status "$port" "$interface" 3<"$leases"
    ) &
else
    watch_servers >/dev/null &
fi
unset SUPERVISOR_SOCKET SUPERVISOR_TOKEN HASSIO_TOKEN

echo "lan-dhcp: serving $interface ($addresses), leases in $leases"
exec dnsmasq --keep-in-foreground --log-facility=- --pid-file --conf-file="$config" \
    --interface="$interface" --dhcp-leasefile="$leases"
