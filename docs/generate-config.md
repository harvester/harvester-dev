# Isolated config

`task generate-config` creates a config directory for one harvester-dev
environment whose subnets, bridges, VNC ports and MACs do not collide with
the host or with other generated configs. Use it to run several environments
on one host, e.g. a few dev setups or CI runners. Copy the directory into a
harvester-dev clone to use it:

```
DIR/
├── config.yaml          # from config.yaml.sample
└── state/keys/id_rsa*   # new SSH key pair, no passphrase
```

```sh
task generate-config -- --prefix dev2 --output ~/harvester-dev-configs/dev2
# or: ./scripts/generate-config.sh --prefix PREFIX --output DIR \
#       [--force [--new-keys]] [--no-reserve]
```

Generate it once per environment and keep it, e.g. a CI runner reuses it on
every run: golden images need the same node IPs, MACs and SSH key every time.
Without `--force` the script fails if `DIR/config.yaml` or
`DIR/state/keys/id_rsa*` exists. `--force` regenerates `config.yaml` (new
subnets and MACs, which invalidates existing golden images) but keeps an
existing key pair; it fails on half a pair. `--force --new-keys` also replaces
the keys, locking you out of VMs and golden images that use the old ones.
`--new-keys` requires `--force`.

DIR may be a harvester-dev checkout: `--output ./` writes the repo's own
`config.yaml` (with `--force` if one exists) and reuses its `state/keys`.
Otherwise the repo's `config.yaml` and `state/` are not touched.

## What it sets

- `provider.domain_prefix` = PREFIX (also the golden `repo_id` and the
  artifacts container name). PREFIX: `[a-z][a-z0-9-]*`, at most 32 chars.
- Bridges `<prefix>-nat`, `<prefix>-mgmt`, `<prefix>-data` if the prefix has
  at most 10 chars (interface names are limited to 15), else
  `hd<first 6 hex of sha1(prefix)>-{nat,mgmt,data}`.
- Free /24 subnets, applied with `scripts/plan-networks.sh`: NAT from
  `192.168.130.0/24`–`192.168.250.0/24`, mgmt and data from
  `10.100.0.0/24`–`10.199.255.0/24`. A subnet is taken if it overlaps a host
  address or route (`ip -4 addr`, `ip -4 route show table all`), any libvirt
  network (active or not) or another reservation.
- A block of 20 VNC ports from 5920–5999 not listening (`ss -ltn`) and not
  reserved: nodes use the first ports, `iso_boot.vnc_port_start` the second
  half. The default pool holds 4 environments. The hand-written ports of
  `config.yaml.sample` (nodes 5951–5954, iso_boot 5961) fall inside it but
  are not reserved, so a running hand-made setup is only avoided while
  its ports are listening.
- Random `52:54:00:xx:xx:xx` MACs for node interfaces and `vip_mac`.
- `provider.libvirt.uri` with the `virtqemud-sock` socket if it exists, else
  `libvirt-sock`.

The result is checked with `scripts/validate-config.py`.

## Reservations and locking

Allocation is serialized with `flock`, and each config's subnets, bridges,
VNC ports and MACs are recorded as host-local reservations, so a generated but
not yet deployed config still reserves them. Reservations
(`<prefix>.yaml`) and the lock file are kept in `/var/lib/harvester-dev`, a
fixed path shared by every user of the host. It is under `/var/lib` because
`/var/tmp` is cleaned up by systemd-tmpfiles on many distros, which would
drop reservations. Create it once per host (the script fails with this
command if it is missing):

```sh
sudo install -d -m 1777 /var/lib/harvester-dev
```

Environments may belong to different Unix users. The dir is sticky (`1777`,
like `/tmp`) and the script creates the lock file with mode `0666`; it fails
naming the path if it cannot write to them. The dir should be root-owned,
because the owner of a sticky dir can delete anyone's files there.
`--force` releases only reservations owned by the current user (or by
anyone, when run as root).

A prefix or output dir already reserved is refused; `--force` releases that
reservation and reserves new resources. To retire an environment, delete its
`<prefix>.yaml`.

A reservation is a YAML file, e.g. `/var/lib/harvester-dev/dev2.yaml`. MACs
and the timestamp are quoted, since YAML 1.1 parsers such as PyYAML read an
all-digit MAC as a number. When reading, every field is optional, so a
hand-written reservation may hold only, say, one subnet.

```yaml
prefix: dev2
output: /home/user/harvester-dev-configs/dev2
created: "2026-12-17T03:00:00Z"
networks:
  nat: {bridge: dev2-nat, subnet: 192.168.130.0/24}
  mgmt: {bridge: dev2-mgmt, subnet: 10.100.0.0/24}
  data: {bridge: dev2-data, subnet: 10.100.1.0/24}
vnc_ports: {min: 5920, max: 5939}
vip_mac: "52:54:00:12:34:56"
nodes:
  - macs: ["52:54:00:2a:bf:8a", "52:54:00:e0:54:dd"]
  - macs: ["52:54:00:19:63:0e", "52:54:00:60:28:64"]
```

## Without a reservation

`--no-reserve` makes a quick local config without the one-time host setup:
it never creates, locks or writes a reservation. It still avoids what is live
on the host and, if the reservations dir exists and is readable, the subnets,
bridges, VNC ports and prefixes reserved there. The result is not reserved, so
a later generation may hand out the same resources. Key protection, `--force`
and `--new-keys` work as usual.
