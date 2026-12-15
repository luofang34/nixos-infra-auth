{ lib, ... }:

# Sample consumer of nixos-infra-auth.
#
# This file is documentation-as-code: it shows the option surface that a
# real deployment repository would set per host. It is NOT wired into the
# flake's nixosConfigurations because the public repo intentionally has no
# provisionable hosts of its own. Copy and adapt.
#
# Real integration coverage lives in tests/vm-test.nix.

{
  networking.hostName = "example-auth";
  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";
  system.stateVersion = "26.11";

  # Eval-safe stubs. A real consumer replaces these with hardware.nix +
  # disko config from their deployment repo.
  boot.loader.grub = {
    enable = true;
    devices = [ "nodev" ];
  };

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };

  users.users.placeholder-admin = {
    isNormalUser = true;
    description = "Placeholder — replace before any deploy";
    extraGroups = [ "wheel" ];
    hashedPassword = null;
    openssh.authorizedKeys.keys = [ ];
  };

  users.allowNoPasswordLogin = true;

  # The option surface this module set exposes. Flip enable flags to true
  # only when DNS, the ACME email, and the secrets file are wired.
  infra-auth = {
    rauthy = {
      enable = false;
      domain = "auth.example.com";
      database.backend = "hiqlite";
      # A sops-nix template in a real deployment; see the option description
      # for the variables it must define.
      secretsEnvFile = "/run/secrets/rendered/rauthy.env";
      backup.s3 = {
        enable = false;
        url = "https://s3.us-east-2.amazonaws.com";
        bucket = "example-auth-backups";
        region = "us-east-2";
      };
    };

    acme = {
      enable = false;
      email = "ops@example.com";
      dns01.provider = "cloudflare";
    };
  };
}
