{ config, lib, pkgs, ... }:

let
  tap = "vm-hermes";
  uplink = "enp9s0";
  guest = "10.77.0.2";
  host = "10.77.0.1";
  # IPv4 host OUTPUT is not restricted here. The guest firewall must also
  # allow these ports only from ${host}; bind host clients to that address.
  hostConnectionPorts = [ "22" "3000:3010" ];
  # Allow only specifically listed LAN services. Add one address/port tuple
  # here for each future integration; all other private destinations are denied.
  lanServices = [
    { name = "Home Assistant"; address = "192.168.1.60"; tcpPorts = [ "8123" ]; }
  ];
  # Host services are exposed to Hermes through a TAP-bound socket proxy, not
  # through the host LAN address or Docker's wildcard-published ports.
  hostServices = [
    { name = "vert"; listenPort = "13001"; target = "127.0.0.1:3001"; }
  ];
  privateRanges = [ "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" ];
  nfsRpcPorts = [ "111" "2049" "20048" ];
  blocked = [
    "0.0.0.0/8" "100.64.0.0/10" "127.0.0.0/8"
    "169.254.0.0/16" "192.0.0.0/24"
    "192.0.2.0/24" "192.88.99.0/24"
    "198.18.0.0/15" "198.51.100.0/24" "203.0.113.0/24"
    "224.0.0.0/4" "240.0.0.0/4"
  ] ++ privateRanges;
  lanPreRules = lib.concatMapStringsSep "\n" (service:
    lib.concatMapStringsSep "\n" (port:
      "-A HERMES-PRE -d ${service.address}/32 -p tcp --dport ${port} -j RETURN"
    ) service.tcpPorts
  ) lanServices;
  lanForwardRules = lib.concatMapStringsSep "\n" (service:
    lib.concatMapStringsSep "\n" (port:
      "-A HERMES-FWD -i ${tap} -s ${guest}/32 -d ${service.address}/32 -p tcp --dport ${port} -m conntrack --ctstate NEW,ESTABLISHED --ctorigsrc ${guest}/32 --ctorigdst ${service.address}/32 --ctorigdstport ${port} -j RETURN"
    ) service.tcpPorts
  ) lanServices;
  hostServicePreRules = lib.concatMapStringsSep "\n" (service:
    "-A HERMES-PRE -d ${host}/32 -p tcp --dport ${service.listenPort} -j RETURN"
  ) hostServices;
  hostServiceInputRules = lib.concatMapStringsSep "\n" (service:
    "-A HERMES-IN -s ${guest}/32 -d ${host}/32 -p tcp --dport ${service.listenPort} -m conntrack --ctstate NEW,ESTABLISHED --ctorigsrc ${guest}/32 --ctorigdst ${host}/32 --ctorigdstport ${service.listenPort} -j RETURN"
  ) hostServices;
  hostServiceFirewallAccepts = lib.concatMapStringsSep "\n" (service:
    "iptables -w -I nixos-fw 1 -i ${tap} -s ${guest}/32 -d ${host}/32 -p tcp --dport ${service.listenPort} -j nixos-fw-accept"
  ) hostServices;
  nfsPreDenyRules = lib.concatMapStringsSep "\n" (port: ''
    -A HERMES-PRE -p tcp --dport ${port} -j DROP
    -A HERMES-PRE -p udp --dport ${port} -j DROP
  '') nfsRpcPorts;
  nfsForwardDenyRules = lib.concatMapStringsSep "\n" (port: ''
    -A HERMES-FWD -i ${tap} -s ${guest}/32 -p tcp --dport ${port} -j DROP
    -A HERMES-FWD -i ${tap} -s ${guest}/32 -p udp --dport ${port} -j DROP
  '') nfsRpcPorts;
  hostServiceSockets = lib.listToAttrs (map (service: {
    name = "hermes-${service.name}-proxy";
    value = {
      description = "TAP-only proxy to alphanix ${service.name}";
      wantedBy = [ "multi-user.target" ];
      # Socket default dependencies order it before sockets.target, but the VM
      # starts after network.target (and therefore after sockets.target).
      unitConfig.DefaultDependencies = false;
      conflicts = [ "shutdown.target" ];
      before = [ "shutdown.target" ];
      requires = [ "microvm@hermes.service" "hermes-tap-address.service" ];
      after = [ "microvm@hermes.service" "hermes-tap-address.service" ];
      partOf = [ "microvm@hermes.service" ];
      listenStreams = [ "${host}:${service.listenPort}" ];
      socketConfig.BindToDevice = tap;
    };
  }) hostServices);
  hostServiceProxies = lib.listToAttrs (map (service: {
    name = "hermes-${service.name}-proxy";
    value = {
      description = "Proxy Hermes connections to alphanix ${service.name}";
      serviceConfig = {
        ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${service.target}";
        DynamicUser = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      };
    };
  }) hostServices);
in
{
  assertions = [
    {
      assertion = config.networking.firewall.enable && config.networking.firewall.backend == "iptables";
      message = "Hermes isolation requires the enabled NixOS iptables firewall.";
    }
  ];

  networking.networkmanager.unmanaged = [ "interface-name:${tap}" ];
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

  # microvm.nix owns the persistent TAP. Do not create a bridge or a second
  # TAP here. A udev-triggered service also handles deletion/recreation; it
  # does nothing at boot if the microVM has not created the device yet.
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="net", KERNEL=="${tap}", TAG+="systemd", ENV{SYSTEMD_WANTS}+="hermes-tap-address.service"
  '';
  systemd.sockets = hostServiceSockets;
  systemd.services = hostServiceProxies // {
    hermes-tap-address = {
      description = "Configure the Hermes microVM TAP";
      wantedBy = [ "multi-user.target" ];
      requires = [ "firewall.service" "microvm-tap-interfaces@hermes.service" ];
      after = [ "firewall.service" "microvm-tap-interfaces@hermes.service" ];
      path = [ pkgs.iproute2 pkgs.procps ];
      serviceConfig.Type = "oneshot";
      script = ''
        if ip link show dev ${tap} >/dev/null 2>&1; then
          sysctl -w net.ipv6.conf.${tap}.disable_ipv6=1
          ip address replace ${host}/30 dev ${tap}
          ip link set dev ${tap} up
        fi
      '';
    };

    # For a microVM named "hermes", do not create or raise the TAP unless the
    # initial firewall setup succeeded. Its udev event supplies the address.
    "microvm-tap-interfaces@hermes" = {
      requires = [ "firewall.service" ];
      after = [ "firewall.service" ];
    };
  };

  # mangle PREROUTING is after conntrack but before Docker's nat PREROUTING;
  # mangle FORWARD is after DNAT but before any filter/FORWARD Docker or
  # Tailscale rules. Guard chains are replaced atomically by iptables-restore.
  # They intentionally survive firewall reload AND stop/failure: NixOS's
  # reload calls extraStopCommands before rebuilding and its normal stop is
  # otherwise fail-open. Only explicit administrator removal removes them.
  networking.firewall.extraCommands = lib.mkAfter ''
    # Check before trusted-interface and established rules too: otherwise
    # a trusted interface could still reach LiteLLM without an explicit port.
    iptables -w -I nixos-fw 1 -p tcp --dport 4000 -j DROP
    iptables -w -I nixos-fw 1 -i ${tap} -s ${guest}/32 -d ${host}/32 -p tcp --dport 4000 -j nixos-fw-accept
    iptables -w -I nixos-fw 1 -i lo -p tcp --dport 4000 -j nixos-fw-accept
    ${hostServiceFirewallAccepts}

    # Fail closed even on first installation or if setup is interrupted. The
    # temporary drops are removed only after all permanent guards are installed.
    iptables -w -t mangle -C PREROUTING -i ${tap} -j DROP 2>/dev/null || \
      iptables -w -t mangle -I PREROUTING 1 -i ${tap} -j DROP
    iptables -w -t mangle -C INPUT -i ${tap} -j DROP 2>/dev/null || \
      iptables -w -t mangle -I INPUT 1 -i ${tap} -j DROP
    iptables -w -t mangle -C FORWARD -i ${tap} -j DROP 2>/dev/null || \
      iptables -w -t mangle -I FORWARD 1 -i ${tap} -j DROP
    iptables -w -t mangle -C FORWARD -o ${tap} -j DROP 2>/dev/null || \
      iptables -w -t mangle -I FORWARD 1 -o ${tap} -j DROP
    ip6tables -w -t mangle -C PREROUTING -i ${tap} -j DROP 2>/dev/null || \
      ip6tables -w -t mangle -I PREROUTING 1 -i ${tap} -j DROP
    ip6tables -w -t mangle -C FORWARD -o ${tap} -j DROP 2>/dev/null || \
      ip6tables -w -t mangle -I FORWARD 1 -o ${tap} -j DROP
    ip6tables -w -t mangle -C OUTPUT -o ${tap} -j DROP 2>/dev/null || \
      ip6tables -w -t mangle -I OUTPUT 1 -o ${tap} -j DROP

    for chain in HERMES-PRE HERMES-IN HERMES-FWD; do
      iptables -w -t mangle -N "$chain" 2>/dev/null || \
        iptables -w -t mangle -n -L "$chain" >/dev/null
    done

    iptables-restore -w --noflush <<'HERMES_RULES'
    *mangle
    -F HERMES-PRE
    -F HERMES-IN
    -F HERMES-FWD
    # Never accept a forged source from the guest.
    -A HERMES-PRE ! -s ${guest}/32 -j DROP
    # Replies only to host-originated SSH, webapp and preview connections.
    ${lib.concatMapStringsSep "\n" (port: "-A HERMES-PRE -s ${guest}/32 -d ${host}/32 -p tcp -m conntrack --ctstate ESTABLISHED --ctdir REPLY --ctorigsrc ${host}/32 --ctorigdst ${guest}/32 --ctorigdstport ${port} -j RETURN") hostConnectionPorts}
    # Explicit integrations are matched before host-local/private-range drops.
    # NFS/RPC is denied globally, including possible public-IP hairpin routes.
    ${nfsPreDenyRules}
    -A HERMES-PRE -d ${host}/32 -p tcp --dport 4000 -j RETURN
    ${hostServicePreRules}
    ${lanPreRules}
    -A HERMES-PRE -m addrtype --dst-type LOCAL -j DROP
    ${lib.concatMapStringsSep "\n" (net: "-A HERMES-PRE -d ${net} -j DROP") blocked}
    -A HERMES-PRE -j RETURN
    # INPUT sees the post-DNAT destination. Also check the original tuple so
    # a DNAT rule cannot redirect an unrelated address to the allowed port.
    ${lib.concatMapStringsSep "\n" (port: "-A HERMES-IN -s ${guest}/32 -d ${host}/32 -p tcp -m conntrack --ctstate ESTABLISHED --ctdir REPLY --ctorigsrc ${host}/32 --ctorigdst ${guest}/32 --ctorigdstport ${port} -j RETURN") hostConnectionPorts}
    -A HERMES-IN -s ${guest}/32 -d ${host}/32 -p tcp --dport 4000 -m conntrack --ctorigdst ${host}/32 --ctorigdstport 4000 -j RETURN
    ${hostServiceInputRules}
    -A HERMES-IN -j DROP
    # Re-check after DNAT, then restrict egress to the physical uplink.
    ${nfsForwardDenyRules}
    ${lanForwardRules}
    ${lib.concatMapStringsSep "\n" (net: "-A HERMES-FWD -i ${tap} -d ${net} -j DROP") blocked}
    -A HERMES-FWD -i ${tap} -s ${guest}/32 -o ${uplink} -j RETURN
    # Only reply-direction packets for a connection initiated by this guest;
    # a LAN-initiated ESTABLISHED flow must never qualify as a return flow.
    -A HERMES-FWD -o ${tap} -i ${uplink} -d ${guest}/32 -m conntrack --ctstate ESTABLISHED --ctdir REPLY --ctorigsrc ${guest}/32 -j RETURN
    # ICMP errors (including path-MTU errors) related to guest egress.
    -A HERMES-FWD -o ${tap} -i ${uplink} -d ${guest}/32 -p icmp -m conntrack --ctstate RELATED --ctdir REPLY --ctorigsrc ${guest}/32 -j RETURN
    -A HERMES-FWD -i ${tap} -j DROP
    -A HERMES-FWD -o ${tap} -j DROP
    -A HERMES-FWD -j RETURN
    COMMIT
    HERMES_RULES

    iptables -w -t mangle -C PREROUTING -i ${tap} -j HERMES-PRE 2>/dev/null || \
      iptables -w -t mangle -I PREROUTING 1 -i ${tap} -j HERMES-PRE
    iptables -w -t mangle -C INPUT -i ${tap} -j HERMES-IN 2>/dev/null || \
      iptables -w -t mangle -I INPUT 1 -i ${tap} -j HERMES-IN
    iptables -w -t mangle -C FORWARD -j HERMES-FWD 2>/dev/null || \
      iptables -w -t mangle -I FORWARD 1 -j HERMES-FWD

    # Docker's filter policy may be DROP. These scoped accepts still depend on
    # HERMES-PRE/FWD to exclude non-public destinations before filter/FORWARD.
    iptables -w -C FORWARD -i ${tap} -s ${guest}/32 -o ${uplink} -j ACCEPT 2>/dev/null || \
      iptables -w -I FORWARD 1 -i ${tap} -s ${guest}/32 -o ${uplink} -j ACCEPT
    iptables -w -C FORWARD -i ${uplink} -o ${tap} -d ${guest}/32 -m conntrack --ctstate ESTABLISHED --ctdir REPLY --ctorigsrc ${guest}/32 -j ACCEPT 2>/dev/null || \
      iptables -w -I FORWARD 1 -i ${uplink} -o ${tap} -d ${guest}/32 -m conntrack --ctstate ESTABLISHED --ctdir REPLY --ctorigsrc ${guest}/32 -j ACCEPT
    iptables -w -C FORWARD -i ${uplink} -o ${tap} -d ${guest}/32 -p icmp -m conntrack --ctstate RELATED --ctdir REPLY --ctorigsrc ${guest}/32 -j ACCEPT 2>/dev/null || \
      iptables -w -I FORWARD 1 -i ${uplink} -o ${tap} -d ${guest}/32 -p icmp -m conntrack --ctstate RELATED --ctdir REPLY --ctorigsrc ${guest}/32 -j ACCEPT
    # Remove any broad accepts installed by an earlier draft, including duplicates.
    while iptables -w -C FORWARD -i ${tap} -j ACCEPT 2>/dev/null; do
      iptables -w -D FORWARD -i ${tap} -j ACCEPT
    done
    while iptables -w -C FORWARD -o ${tap} -j ACCEPT 2>/dev/null; do
      iptables -w -D FORWARD -o ${tap} -j ACCEPT
    done
    iptables -w -t nat -C POSTROUTING -s ${guest}/32 -o ${uplink} -j MASQUERADE 2>/dev/null || \
      iptables -w -t nat -A POSTROUTING -s ${guest}/32 -o ${uplink} -j MASQUERADE

    # The IPv6 drops above are permanent. Remove the IPv4 temporary drops;
    # the installed chains now apply to both directions instead.
    iptables -w -t mangle -D PREROUTING -i ${tap} -j DROP
    iptables -w -t mangle -D INPUT -i ${tap} -j DROP
    iptables -w -t mangle -D FORWARD -i ${tap} -j DROP
    iptables -w -t mangle -D FORWARD -o ${tap} -j DROP
  '';
}