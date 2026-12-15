# nixos-infra-auth

NixOS modules for a self-hosted [Rauthy](https://github.com/sebadob/rauthy)
OIDC identity provider behind nginx/ACME. Domain-decoupled — modules take
the FQDN as an option, not a hardcoded string — so one module set drives
staging and production, and several deployments.

**Status: experimental, built primarily for the author's own deployments.**
Contributions and audit are welcome; no promises about stability, API
compatibility, or support.

## Usage

```nix
# flake.nix in your deployment repository
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    infra-auth-modules = {
      url = "github:luofang34/nixos-infra-auth";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, infra-auth-modules, ... }: {
    nixosConfigurations.my-auth = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        infra-auth-modules.nixosModules.default
        ./hosts/my-auth/default.nix
      ];
    };
  };
}
```

```nix
# hosts/my-auth/default.nix
{ config, ... }:
{
  infra-auth = {
    rauthy = {
      enable = true;
      domain = "auth.example.com";
      database.backend = "hiqlite";
      secretsEnvFile = config.sops.templates."rauthy.env".path;
    };
    acme = {
      enable = true;
      email = "ops@example.com";
    };
  };
}
```

See `hosts/example/default.nix` for more of the option surface.

## Modules

Each importable individually as `nixosModules.<name>`, or all together as
`nixosModules.default`.

| Module | Provides |
|---|---|
| `ssh` | `services.openssh` — key-only, no root |
| `security` | Firewall (22/80/443), sysctl, coredumps off |
| `rauthy-server` | Rauthy systemd service (`infra-auth.rauthy.*`): embedded Hiqlite or external Postgres, declarative public clients, Hiqlite backup to S3 |
| `rauthy-package` | Defaults `infra-auth.rauthy.package` to this flake's pinned Rauthy |
| `nginx-acme` | `services.nginx` + `security.acme` in front of Rauthy (`infra-auth.acme.*`), DNS-01 or HTTP-01 |

## Rauthy version

Rauthy is packaged only in `nixos-unstable`, so this flake carries a
`nixpkgs-unstable` input used for that one package. Its lock entry is the
Rauthy version every consumer gets by default.

A Rauthy upgrade migrates the database and a NixOS rollback does not undo
it. A consumer that must control the upgrade moment separately from module
changes either sets `infra-auth.rauthy.package` itself or points the input
at its own pin:

```nix
infra-auth-modules.inputs.nixpkgs-unstable.follows = "nixpkgs-unstable";
```

Read Rauthy's release notes before bumping: some releases only accept an
upgrade from the release directly before them.

## Secrets

The rendered `config.toml` lives in the Nix store and holds no secret.
Rauthy reads every secret from the environment file named by
`infra-auth.rauthy.secretsEnvFile`; the option description lists the
variables.

## Backup and restore

- **Hiqlite:** `infra-auth.rauthy.backup.s3` turns on Rauthy's scheduled,
  encrypted backup to an S3 bucket. A backup is readable only with the
  `ENC_KEYS` entry it was made with, so that key must be kept wherever the
  backups are.
- **Postgres:** back up the database itself (`pg_dump` or WAL archiving);
  the S3 option refuses to evaluate on this backend.
- **Restore (Hiqlite):** stop Rauthy, move the state directory aside, write
  `HQL_BACKUP_RESTORE=s3:<object>` to `/run/rauthy-restore.env`, start
  Rauthy, then delete that file. The file lives on a tmpfs so a reboot
  cannot replay the restore.

## Also exposed

```
lib.mkLintChecks          # consumer flake.checks builder (fmt/deadnix/statix/forbidden-patterns)
lib.forbiddenPatternsFile # path
lib.allowedPortsFile      # path
apps.<sys>.smoke-test     # `nix run .#smoke-test -- <fqdn>` after deploy
.github/workflows/nix-flake-check.yml  # reusable workflow (workflow_call)
```

## Development

```sh
nix flake check        # fmt + deadnix + statix + forbidden-patterns + vmTest (Linux)
nix develop            # devShell
```

CI runs lint + vmTest on `ubuntu-24.04-arm`. The vmTest boots Rauthy and
checks discovery, the JWKS and the declared clients.

## Design constraints

See [CLAUDE.md](./CLAUDE.md). The short version: domain-decoupled,
upstream-friendly, no host-specific anything in this repo.

## License

AGPL-3.0. See [LICENSE](./LICENSE).
