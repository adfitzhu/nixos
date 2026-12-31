# Hermes VM: operations

## Configuration and access

- `flake.nix` pins Hermes and microvm.nix and defines `hermes-vm`.
  `hosts/hermes-vm.nix` configures the guest and the Hermes service;
  `hosts/alphanix/default.nix` installs the VM, SSH tunnel and preview relay;
  `hosts/alphanix/hermes-network.nix` controls guest network access.
- The QEMU guest runs on alphanix with 4 vCPUs, 8 GiB RAM and an ephemeral
  root. Its persistent 96 GiB sparse image is
  `/vol/microvms/hermes/hermes-state.img`. It contains Hermes state, secrets,
  the guest SSH host key, writable Nix store overlay and Nix database. Existing
  images are not automatically resized. A full image affects both Nix and
  Hermes; monitor guest and host free space.
- The image is included in alphanix's `/vol` btrbk snapshots, configured for
  weekly replication to webserver. Snapshots taken while the VM runs are
  crash-consistent, not application-consistent. Test restores; stop the VM
  before a snapshot when a clean backup is needed, and before restoring the
  image. The image contains credentials; keep the Nix overlay and database
  together.
- Hermes runs as `hermes`, with a local terminal backend, manual approvals and
  the host LiteLLM endpoint as its model provider. The guest has no sudo, no
  Docker, no NFS or VirtioFS host share and no direct checkout of this repo.
  Manual approvals are not an OS security boundary.
- The Webapp listens on guest `127.0.0.1:9120`. The host's
  `hermes-web-tunnel.service` SSH-forwards host `127.0.0.1:19120` to it.
  Tailscale Serve, configured separately from Nix, exposes
  **https://alphanix.tail6cb4.ts.net/** to devices allowed by tailnet policy.
  It uses a separate Hermes username/password, not a Nous account. The basic
  login has no MFA; anyone signed in can control Hermes. Never use Funnel.
  Check `tailscale serve status` after recovery or Tailscale changes. If the
  tunnel fails, Serve does not turn itself off; another local process could
  occupy the port, so disable the route until the correct listener is verified.
- Hermes Desktop can avoid starting its local gateway by making the VM
  connection Primary in Settings → Connections and selecting primary startup.

## Network policy

The host TAP is `vm-hermes`, with host `10.77.0.1` and guest `10.77.0.2`.
Guest-initiated access to private services is limited to:

| Service | Guest destination | Purpose |
| --- | --- | --- |
| Home Assistant | `192.168.1.60:8123` TCP | LAN service |
| Vert | `10.77.0.1:13001` TCP | TAP-only proxy to host `127.0.0.1:3001` |
| LiteLLM | `10.77.0.1:4000` TCP | Model API |

Other RFC1918 addresses and the Tailscale `100.64.0.0/10` range are blocked;
there are currently no guest-initiated tailnet exceptions. NFS/RPC ports 111,
2049 and 20048 are denied over TCP and UDP even to public addresses. IPv6 is
disabled in the guest and blocked on the TAP. The guest firewall permits
host-originated SSH and preview ports 3000–3010 only from `10.77.0.1`.

General outbound Internet access remains available. Network rules do not stop
an allowed service or public relay from reaching other destinations, and are
not a guarantee against exfiltration. Tailnet policy separately governs access
to the Webapp and preview nodes; review grants before exposing either.

To allow another service, edit `hosts/alphanix/hermes-network.nix`:

- Add an exact IPv4 address and TCP port to `lanServices` for a LAN service.
- For an alphanix service, add a unique `hostServices` entry with its TAP
  `listenPort` and a host-loopback `target`. Use that TAP port from the guest.
- Tailnet destinations need an explicit, reviewed firewall change; adding an
  address to `lanServices` alone does not override the `100.64.0.0/10` block
  in the forwarding chain. Do not expose NFS or add a host filesystem share.

Review and switch the host configuration, then test the allowed endpoint and
an unrelated denied endpoint from the guest. Host firewall changes alone do
not require restarting the guest. Test after firewall, Docker or routing
changes too; no exhaustive runtime isolation test is implied by these rules.

## Credentials and provisioning

These are runtime files, **not** Nix store paths or Git content:

| Location | Contents |
| --- | --- |
| Guest `/var/lib/hermes/.hermes/.env` | `OPENAI_API_KEY`, currently the LiteLLM **master key** |
| Guest `/var/lib/hermes/.hermes/webapp-auth.env` | Webapp username, password hash and session-signing secret |
| Guest `/nix/.rw-store/ssh/ssh_host_ed25519_key` | Persistent guest SSH host private key |
| Host `/home/adam/.ssh/hermes_vm` | Dedicated SSH private key for the host-to-guest tunnel |
| Host `/home/adam/.ssh/known_hosts` | Recorded guest SSH host key; verify its fingerprint independently |

The master key can administer LiteLLM and use paid models; Hermes and processes
running as its user can use or disclose it. Do not put keys or passwords in
Nix, Git, shell history, logs, screenshots or chat. Back up the host SSH key
and protect it; do not blindly accept a changed guest host key.

For initial setup or rotation, connect from alphanix as the `hermes` user:

```sh
ssh -F /dev/null -i /home/adam/.ssh/hermes_vm -o StrictHostKeyChecking=yes hermes@10.77.0.2
```

If the guest host key is not already known, first verify its fingerprint via a
trusted console; do not bypass verification. In the guest, provision the
LiteLLM key interactively. **This replaces the entire existing `.env` file**;
preserve any other needed settings first. Do not enter an OpenRouter key.

```sh
umask 077
mkdir -p "$HOME/.hermes"
read -rs -p 'LiteLLM master key: ' key; echo
if [ -n "$key" ]; then printf 'OPENAI_API_KEY=%s\n' "$key" > "$HOME/.hermes/.env"; fi
unset key
```

Still in the guest, run `hermes-webapp-auth provision` and enter a username
and a unique password of at least 16 characters at its prompts. It writes a
private credential file and preserves the existing signing secret on password
rotation; do not assume rotation revokes existing sessions. The service
preflight requires the credentials; after rotation or if the service does not
recover, restart the VM from the host during planned downtime, then verify
`systemctl is-active hermes-agent` in the guest. The guest user cannot restart
the system service with sudo.

## Deploy and check

On alphanix, review all changes first. New files needed by a Git-backed flake
must be tracked before the build. Validate the host configuration with:

```sh
cd /home/adam/github/nixos
nix build --impure --no-write-lock-file --no-link .#nixosConfigurations.alphanix.config.system.build.toplevel
```

The owner performs the host switch. For a guest configuration change, install
the newly built guest runner and restart the VM explicitly; this interrupts
guest jobs. A host-only firewall or preview change does not require this VM
restart. Secrets and other state remain on the existing image. The install
service updates the `current` runner; the restart boots it.

```sh
sudo nixos-rebuild switch --flake /home/adam/github/nixos#alphanix
sudo systemctl restart install-microvm-hermes.service
sudo systemctl restart microvm@hermes.service
```

Check `systemctl status microvm@hermes hermes-web-tunnel` on alphanix and
`systemctl is-active hermes-agent` in the guest. Confirm
`ss -ltnp 'sport = :19120'` shows the expected SSH listener on host loopback, and
`tailscale serve status` shows the intended tailnet-only mapping. Verify
anonymous access is denied and sign-in works from an allowed tailnet device.
Do not make paid model requests without the owner's authorization.

If the Serve mapping needs to be created again, first review existing Serve
routes and tailnet grants, verify the SSH listener is the correct tunnel and
confirm the Webapp rejects anonymous requests. If HTTPS port 443 is available,
the host administrator can run `sudo tailscale serve --bg 19120`; verify the
result with `tailscale serve status` and test sign-in from the tailnet. The
route can be disabled with `sudo tailscale serve --https=443 off`; review
other mappings on that port before doing so. Serve state is not in this repo.

## Tailnet previews

`hermes-preview.service` is a separate tsnet node and HTTPS reverse proxy,
not the Webapp Serve route. The node is authorized as
`hermes-preview.tail6cb4.ts.net`, and an owner-tested page was reachable over
HTTPS. WebSockets have not been verified. If reauthorization is needed, review
tailnet grants, then check `journalctl -u hermes-preview.service -b --no-pager`
for its sign-in URL. Treat that URL as a temporary credential; the owner opens
it privately and approves the device. Confirm the actual node hostname from
the journal; MagicDNS and Tailscale HTTPS certificates must be enabled.

Once authorized, a guest web server must bind `10.77.0.2` or `0.0.0.0`:
guest port 3000 maps to `https://hermes-preview.tail6cb4.ts.net/`, and guest
ports 3001–3010 map to the same hostname with the matching HTTPS port. Test
assets and WebSockets as needed. The proxy does not start the app.
Stop `hermes-preview.service` to disable previews without disabling the Webapp.

Previews are **not protected by the Hermes Webapp password**. Tailnet grants
control who can reach them. Preview ports share a hostname and cookies, and
generated apps can make cross-site requests; do not expose secrets in them.
