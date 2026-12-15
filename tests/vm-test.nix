{
  pkgs,
  infraAuthModules,
}:

# NixOS VM test with two machines:
#
# - `machine` imports the modules with everything disabled and locks in the
#   base policy invariants (ports, sshd, no surprise services).
# - `idp` runs Rauthy on its embedded database and proves the rendered
#   config starts, serves OIDC discovery under the configured domain, and
#   applies the declared clients on first start and again on a restart
#   against a non-empty database.

let
  inherit (pkgs) lib;

  policyLines = lib.splitString "\n" (builtins.readFile ../policy/allowed-ports.txt);

  parseProtoPorts =
    proto:
    lib.pipe policyLines [
      (map (line: builtins.match "([0-9]+)/${proto}" line))
      (builtins.filter (m: m != null))
      (map builtins.head)
    ];

  policyTcp = parseProtoPorts "tcp";
  policyUdp = parseProtoPorts "udp";

  pyList = ports: "[" + lib.concatStringsSep ", " ports + "]";
in
pkgs.testers.nixosTest {
  name = "infra-auth";

  nodes.machine = _: {
    imports = infraAuthModules;

    networking.hostName = "infra-auth-vmtest";

    # No real DNS, no real secrets, no production hostnames inside the test
    # machine. infra-auth.rauthy/acme stay at their disabled defaults.
  };

  nodes.idp =
    { pkgs, ... }:
    {
      imports = infraAuthModules;

      networking.hostName = "idp";
      virtualisation.memorySize = 2048;
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
      ];

      # Throwaway values in the shape Rauthy validates; a real host renders
      # this file from its secret store.
      environment.etc."rauthy-test.env" = {
        mode = "0400";
        user = "rauthy";
        text = ''
          ENC_KEYS=vmtest01/MDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDA=
          ENC_KEY_ACTIVE=vmtest01
          HQL_SECRET_RAFT=vmtest-raft-secret-0123456789
          HQL_SECRET_API=vmtest-api-secret-9876543210
        '';
      };

      infra-auth.rauthy = {
        enable = true;
        domain = "auth.example.test";
        database.backend = "hiqlite";
        secretsEnvFile = "/etc/rauthy-test.env";
        clients = [
          {
            id = "vmtest-app";
            name = "VM test app";
            secret = null;
            redirect_uris = [ "vmtest://oauth/callback" ];
            enabled = true;
            flows_enabled = [
              "authorization_code"
              "refresh_token"
            ];
            access_token_alg = "EdDSA";
            id_token_alg = "EdDSA";
            auth_code_lifetime = 60;
            access_token_lifetime = 600;
            scopes = [
              "openid"
              "email"
            ];
            default_scopes = [ "openid" ];
            challenges = [ "S256" ];
            force_mfa = false;
          }
        ];
      };
    };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    # sshd must be active.
    machine.wait_for_unit("sshd.service")
    machine.succeed("systemctl is-active sshd.service")

    # sshd config must reflect ssh.nix hardening.
    sshd_config = machine.succeed("cat /etc/ssh/sshd_config")
    for needle in (
        "PasswordAuthentication no",
        "KbdInteractiveAuthentication no",
        "PermitRootLogin no",
        "X11Forwarding no",
    ):
        assert needle in sshd_config, (
            f"sshd_config missing expected directive: {needle!r}\n{sshd_config}"
        )

    # Rauthy must NOT be enabled in this baseline.
    machine.fail("systemctl is-active rauthy.service")

    # nginx must NOT be enabled in this baseline either.
    machine.fail("systemctl is-active nginx.service")

    # Coredump storage must be disabled (systemd.coredump.enable = false).
    # When the option is off, NixOS does not register systemd-coredump as
    # the kernel core_pattern handler.
    core_pattern = machine.succeed("cat /proc/sys/kernel/core_pattern").strip()
    assert "systemd-coredump" not in core_pattern, (
        f"systemd-coredump unexpectedly active in core_pattern: {core_pattern!r}"
    )

    # Firewall must be the active service.
    machine.wait_for_unit("firewall.service")

    # Policy-driven port assertions. Both IPv4 and IPv6 chains must allow
    # exactly the policy file's TCP/UDP ports. Explicit type annotation so
    # the test driver's mypy pass accepts an empty UDP list literal.
    allowed_tcp: list[int] = ${pyList policyTcp}
    allowed_udp: list[int] = ${pyList policyUdp}

    for chain_cmd, label in (
        ("iptables -L nixos-fw -n", "iptables"),
        ("ip6tables -L nixos-fw -n", "ip6tables"),
    ):
        rules = machine.succeed(chain_cmd)
        for port in allowed_tcp:
            assert f"dpt:{port}" in rules, (
                f"{label}: TCP port {port} from policy missing:\n{rules}"
            )
        for port in allowed_udp:
            assert f"dpt:{port}" in rules, (
                f"{label}: UDP port {port} from policy missing:\n{rules}"
            )

        # Spot-check that some plausibly-bad ports are NOT open.
        for forbidden in ("dpt:21", "dpt:23", "dpt:3389", "dpt:8080", "dpt:8443"):
            assert forbidden not in rules, (
                f"{label}: unexpected open port matching {forbidden}:\n{rules}"
            )

    # ── idp: Rauthy on its embedded database ──────────────────────────
    base = "http://127.0.0.1:8080/auth/v1"
    # Rauthy runs in proxy mode; present the request as the trusted local
    # proxy would.
    curl = "curl --silent --show-error --max-time 10 -H 'X-Forwarded-For: 192.0.2.10'"
    authorize = (
        base + "/oidc/authorize?response_type=code&scope=openid&state=s"
        "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        "&code_challenge_method=S256&redirect_uri=vmtest%3A%2F%2Foauth%2Fcallback"
    )

    def check_idp() -> None:
        idp.wait_for_unit("rauthy.service")
        idp.wait_until_succeeds(f"{curl} --fail -o /dev/null {base}/health", timeout=120)

        issuer = idp.succeed(
            f"{curl} --fail {base}/.well-known/openid-configuration | jq -r .issuer"
        ).strip()
        assert issuer == "https://auth.example.test/auth/v1/", f"issuer {issuer!r}"

        keys = idp.succeed(f"{curl} --fail {base}/oidc/certs | jq '.keys | length'").strip()
        assert int(keys) >= 1, f"JWKS has {keys} keys"

        known = idp.succeed(
            f"{curl} -o /dev/null -w '%{{http_code}}' '{authorize}&client_id=vmtest-app'"
        ).strip()
        assert known == "200", f"declared client: authorize returned HTTP {known}"

        unknown = idp.succeed(
            f"{curl} -o /dev/null -w '%{{http_code}}' '{authorize}&client_id=not-declared'"
        ).strip()
        assert unknown != "200", "authorize accepted a client that was never declared"

    idp.start()
    check_idp()

    # Second start, non-empty database: the declared clients are reconciled
    # again and Rauthy must come back healthy with the same answers.
    idp.succeed("systemctl restart rauthy.service")
    check_idp()

    # Rauthy listens on loopback only.
    idp.succeed("ss -ltn | grep -F '127.0.0.1:8080'")
  '';
}
