{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.media-server.vpn;
  ns = cfg.namespace;

  # Generate resolv.conf nameserver lines from a list of addresses.
  nameserverLines = addrs: lib.concatMapStrings (a: "nameserver ${a}\n") addrs;
  dnsAddrs = if cfg.dns != null then cfg.dns else [ "1.1.1.1" ];
in
{
  options.media-server.vpn = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Enable WireGuard VPN network namespace for isolating service traffic.
        Services with VPN confinement enabled will run in a network namespace
        where WireGuard is the only network interface, providing a built-in
        kill switch and IP leak protection.

        Set privateKeyFile to the path of a file containing just the base64
        private key (one line, no [Interface] header). Generate from your
        provider's wg-quick config:

          awk '/^PrivateKey/ {print $3}' vpn.conf > vpn-key
      '';
    };
    privateKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/etc/nixos/secrets/vpn-key";
      description = ''
        Absolute path to file containing the WireGuard private key (base64, one line).
      '';
    };
    address = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default = null;
      example = [ "10.5.0.2/32" ];
      description = ''
        IP address(es) of the WireGuard interface inside the namespace.
        Pass a list so both IPv4 and IPv6 can be included if the provider
        assigns both (e.g. Proton VPN WireGuard configs).
      '';
    };
    peerPublicKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Base64 public key of the WireGuard peer";
    };
    endpoint = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "is80.nordvpn.com:51820";
      description = "Endpoint of the WireGuard peer (host:port)";
    };
    dns = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default = null;
      example = [ "10.2.0.1" ];
      description = ''
        DNS server(s) for the network namespace. Falls back to 1.1.1.1 if
        not set. Pass a list when the provider gives multiple resolvers
        (e.g. Proton VPN provides both IPv4 and IPv6 DNS addresses).
      '';
    };
    persistentKeepalive = lib.mkOption {
      type = lib.types.int;
      default = 25;
      description = "Persistent keepalive interval in seconds";
    };
    namespace = lib.mkOption {
      type = lib.types.str;
      default = "vpn";
      description = "Name of the network namespace";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.privateKeyFile != null;
        message = "media-server.vpn.privateKeyFile must be set when VPN is enabled";
      }
      {
        assertion = cfg.address != null;
        message = "media-server.vpn.address must be set when VPN is enabled";
      }
      {
        assertion = cfg.peerPublicKey != null;
        message = "media-server.vpn.peerPublicKey must be set when VPN is enabled";
      }
      {
        assertion = cfg.endpoint != null;
        message = "media-server.vpn.endpoint must be set when VPN is enabled";
      }
    ];

    # Loaded at boot so the per-netns congestion control write below can
    # succeed. BBR is what the confined services actually use.
    boot.kernelModules = [ "tcp_bbr" ];

    networking.wireguard.interfaces."wg-${ns}" = {
      ips = cfg.address;
      privateKeyFile = cfg.privateKeyFile;
      interfaceNamespace = ns;
      peers = [
        {
          publicKey = cfg.peerPublicKey;
          allowedIPs = [
            "0.0.0.0/0"
            "::/0"
          ];
          endpoint = cfg.endpoint;
          persistentKeepalive = cfg.persistentKeepalive;
        }
      ];
    };

    # Ensure the netns exists before the WireGuard interface is brought up.
    systemd.services."wireguard-wg-${ns}" = {
      bindsTo = [ "create-netns-${ns}.service" ];
      after = [ "create-netns-${ns}.service" ];
      # Remove stale interface left behind by a failed teardown.
      # On failed restarts, `ip link add wg-vpn type wireguard` succeeds in the
      # init namespace but `ip link set wg-vpn netns vpn` fails (namespace
      # doesn't exist), leaving a ghost interface. Clean up both namespaces
      # so wg-quick doesn't hit "already exists" or "File exists".
      preStart = lib.mkAfter ''
        ip link del wg-${ns} 2>/dev/null || true
        ip netns exec ${ns} ip link del wg-${ns} 2>/dev/null || true
      '';
    };

    systemd.services."create-netns-${ns}" = {
      description = "Create network namespace ${ns}";
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.iproute2
        pkgs.procps
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Hardening that does NOT create a mount namespace.
        # Options like PrivateTmp, ProtectHome, ProtectKernelTunables, etc.
        # create private mount namespaces, which prevent `ip netns add` from
        # persisting its bind mount at /var/run/netns/ to the host filesystem.
        # Since the namespace reference disappears when the service exits, the
        # network namespace is destroyed. This service only runs `ip netns add`
        # and writes a resolv.conf — the remaining hardening is sufficient.
        NoNewPrivileges = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        LockPersonality = true;
        RemoveIPC = true;
        KeyringMode = "private";
        RestrictSUIDSGID = true;
        ProtectHostname = true;
        RuntimeDirectory = "netns";
      };
      script = ''
                ip netns add ${ns} 2>/dev/null || true
                ip netns exec ${ns} ip link set lo up

                # TCP sysctls are per-netns. A new namespace only inherits them
                # from the init namespace at creation, so set them explicitly
                # here for the confined services.
                ip netns exec ${ns} sysctl -q -w \
                  net.ipv4.tcp_congestion_control=bbr \
                  net.ipv4.tcp_rmem="4096 131072 33554432" \
                  net.ipv4.tcp_wmem="4096 65536 33554432"

                # Write DNS configuration for confined services.
                # Use the configured DNS servers if available, otherwise fall
                # back to a public resolver.
                mkdir -p /etc/netns/${ns}
                cat > /etc/netns/${ns}/resolv.conf << EOF
        ${nameserverLines dnsAddrs}
        options edns0 trust-ad
        EOF
      '';
    };
  };
}
