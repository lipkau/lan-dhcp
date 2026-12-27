# LAN DHCP

Runs [dnsmasq](https://thekelleys.org.uk/dnsmasq/doc.html) as the DHCPv4 server for your network. dnsmasq
reads a `dnsmasq.conf` that you write; the app adds nothing to it.

## Before you start

A network may have only one DHCP server. Before you start this app, turn off the DHCP server in your router, the
one in AdGuard Home if you use it, and any other. Two servers answering the same request leave devices with
conflicting addresses.

The app therefore doesn't start on its own. It runs only after you start it, and starts on boot only after you turn
on **Start on boot**. Turn that on once this app is your network's DHCP server.

Give this host a static IPv4 address under **Settings → System → Network**.
It can't get one from the DHCP server it runs itself.

## Install

1. Add the repository: **Settings → Apps → App store → ⋮ → Repositories**, enter
   `https://github.com/lipkau/lan-dhcp`.
2. Install **LAN DHCP**. Don't start it yet.

## Configure

1. Set the **Network interface** option to the interface of this host that is connected to your network, for example
   `end0` on a Home Assistant Yellow. **Settings → System → Network** lists the interfaces.
2. Put your `dnsmasq.conf` into the app's configuration folder. The Samba share shows it as
   `addon_configs/<id>_lan_dhcp`. Home Assistant creates the folder when you install the app. dnsmasq reads it as
   `/config`, so refer to other files there by that path, for example `conf-file=/config/reservations.conf`.

A minimal configuration for a /24 behind a router at `192.168.1.1`:

```ini
# DHCP only; leave DNS to your existing resolver.
port=0
dhcp-authoritative
dhcp-range=192.168.1.100,192.168.1.199,255.255.255.0,12h
dhcp-option=option:router,192.168.1.1
dhcp-option=option:dns-server,192.168.1.1
```

The [dnsmasq manual](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html) lists every option. Leave out
`dhcp-leasefile`, `log-facility` and `pid-file`: the app sets them.

## Start

Start the app and open its log. On a good start it shows the interface with its address, any merged leases, and the
DHCP ranges dnsmasq serves. It stops with a message in the log if:

- `dnsmasq.conf` is missing or fails `dnsmasq --test`,
- the interface doesn't exist or is loopback,
- the interface has no IPv4 address for five minutes.

The five minutes cover a power cut, after which Home Assistant can be up before the switch or router it is plugged into.
Until the interface has an address, the log says that the app is waiting, and it serves no leases.

The app also asks for other DHCP servers, which takes five seconds. If the log says
`another DHCP server answers on this network`, turn off the server at that address, or stop this app. The app starts
anyway, so that a stray device can't keep it from serving.

While it serves, the app repeats this check every hour, because a router can turn its DHCP server back on after an update or a reset.
The log says when another server appears and when it stops answering, and **Open Web UI** shows the latest result.
The check can miss a server that is slow to answer or doesn't know this host.
Your own server answers the check too, so the log shows this host's MAC address every hour.
The check takes no lease.

Then connect a device and check it gets an address from the expected range.

## Leases

In Home Assistant, select **Open Web UI** on the running app to see its serving interface and current IPv4 leases.
The page requires Supervisor 2026.10.2 or later.
It is available to administrators and shows clock times in UTC.
Select **Refresh** for the latest leases.
If the page is unavailable after startup, check the app log and restart the app to reconnect it to Supervisor.

If the page warns about another DHCP server, turn that server off first: it can give devices an address that is already in use.

If a device has no network, look for its address, name or MAC address on the page:

- **It is listed:** its address is reserved, by this server or by a seed from the previous one.
  Look at its connection, the router or DNS next.
- **It is missing:** reconnect it, select **Refresh**, then look for its MAC address in the app log.
  If the log doesn't mention it, its request didn't reach this server.
  Phones often use a private MAC address, which differs from the one on their label.
  With `quiet-dhcp` in `dnsmasq.conf`, the log doesn't show requests.

**Lease file last changed** moves when a device gets or renews an address, when a lease ends, and when the app starts.
If it stays the same while you reconnect devices, the server is probably not handing out addresses.
A device with a lease that never expires doesn't change it when it reconnects.

dnsmasq keeps its leases in the app's data folder. They survive restarts and updates; uninstalling the app deletes
them.

To take over from another DHCP server without handing out addresses its clients still hold, export its leases in
dnsmasq's lease format to `dnsmasq.leases.seed` in the configuration folder and start the app. On every start it
drops its expired leases, then adds the seed's entries that have not expired and whose MAC and address no live
lease holds, so a seed never overrides a lease the app handed out. Delete the seed once its leases have expired.

Each line of the seed holds one lease:

```text
<expiry> <MAC> <IPv4 address> <name> <client ID>
```

- The expiry is in seconds since 1970; `0` means the lease never expires.
  Such a lease keeps its address reserved, and every start adds it again until you delete the seed.
- The MAC uses colons, in upper or lower case.
- The name and client ID are optional.
  Without them, or if dnsmasq could not read them, the app keeps the lease and writes `*` in their place.

The app starts even if the seed has lines it cannot use.
Its log names the first 20 of them with the reason, and ends with a warning that counts them all.
Check that warning before you rely on a seed: dnsmasq may give the address of a skipped line to another device.

## AppArmor

On hosts with AppArmor, Supervisor loads the app's profile. dnsmasq can read files in `/config` and write its
lease database in `/data`. Keep configuration includes and host lists under `/config` and make them readable by
the process. The profile blocks external scripts, extra output files and IPv6 router advertisements. Check the
host log for AppArmor denials if an option fails.

## Support

Report problems in the [issue tracker](https://github.com/lipkau/lan-dhcp/issues).
