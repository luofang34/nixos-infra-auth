{
  config,
  lib,
  pkgs,
  ...
}:

# Rauthy OIDC identity provider behind a loopback listener.
#
# nixpkgs ships no `services.rauthy` module, so this file owns the systemd
# unit. Every secret reaches Rauthy as an environment variable from
# `secretsEnvFile` (environment wins over config.toml inside Rauthy); the
# rendered config.toml is world-readable in the Nix store and must stay
# secret-free.
#
# Rauthy refuses to start on unknown or misplaced config keys, so every key
# rendered here must exist in the reference config of the Rauthy version in
# use. `settings` is the escape hatch for keys this module does not model.

let
  cfg = config.infra-auth.rauthy;
  toml = pkgs.formats.toml { };
  json = pkgs.formats.json { };

  usesPostgres = cfg.database.backend == "postgres";
  pg = cfg.database.postgres;
  inherit (cfg.backup) s3;

  bootstrapDir = pkgs.writeTextDir "clients.json" (builtins.toJSON cfg.clients);

  generatedSettings = {
    server = {
      pub_url = cfg.domain;
      scheme = "http"; # the reverse proxy terminates TLS
      listen_address = "127.0.0.1";
      port_http = cfg.port;
      proxy_mode = true;
      trusted_proxies = cfg.trustedProxies;
    };
    database =
      if usesPostgres then
        {
          hiqlite = false;
          pg_host = pg.host;
          pg_port = pg.port;
          pg_user = pg.user;
          pg_db_name = pg.dbName;
          pg_tls = pg.tls;
          pg_tls_no_verify = pg.tlsNoVerify;
        }
      else
        { hiqlite = true; };
    webauthn = {
      rp_id = cfg.domain;
      rp_origin = "https://${cfg.domain}:443"; # Rauthy requires an explicit port
      rp_name = cfg.rpName;
      force_uv = true;
      no_password_exp = true;
    };
    cluster = {
      node_id = 1;
      nodes = [ "1 localhost:8100 localhost:8200" ];
      # Hiqlite keeps its cache WAL and snapshots here even on Postgres.
      data_dir = "${cfg.stateDir}/data";
    }
    // lib.optionalAttrs s3.enable {
      s3_url = s3.url;
      s3_bucket = s3.bucket;
      s3_region = s3.region;
      s3_path_style = s3.pathStyle;
    };
    bootstrap = {
      admin_email = cfg.bootstrapAdminEmail;
    }
    // lib.optionalAttrs (cfg.clients != [ ]) {
      bootstrap_dir = "${bootstrapDir}";
      reconcile = true;
    };
  };
in
{
  options.infra-auth.rauthy = {
    enable = lib.mkEnableOption "Rauthy OIDC identity provider";

    package = lib.mkOption {
      type = lib.types.package;
      description = ''
        Rauthy package. The flake's `rauthy-package` module (part of
        `nixosModules.default`) defaults this to the Rauthy of the flake's
        `nixpkgs-unstable` input. A host that must stay on another Rauthy
        version sets it explicitly: Rauthy upgrades migrate the database and
        cannot be undone by a NixOS rollback.
      '';
    };

    domain = lib.mkOption {
      type = lib.types.str;
      example = "auth.example.com";
      description = ''
        Public FQDN. Also the WebAuthn relying-party id: changing it
        invalidates every registered passkey.
      '';
    };

    rpName = lib.mkOption {
      type = lib.types.str;
      default = "Rauthy";
      description = "WebAuthn relying-party display name.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Loopback HTTP port the reverse proxy forwards to.";
    };

    trustedProxies = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "127.0.0.1/32" ];
      description = "Source addresses Rauthy accepts forwarded requests from.";
    };

    adminAllowFrom = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "203.0.113.7" ];
      description = ''
        Addresses or CIDRs allowed to reach the admin UI through the reverse
        proxy (`infra-auth.acme`). Empty means no address restriction. The
        admin API still requires an admin session either way; this only
        hides the UI. Only meaningful when clients connect to nginx directly,
        not through a CDN.
      '';
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/rauthy";
      description = "Persistent state directory.";
    };

    bootstrapAdminEmail = lib.mkOption {
      type = lib.types.str;
      default = "admin@${cfg.domain}";
      defaultText = lib.literalExpression ''"admin@<domain>"'';
      description = ''
        Initial admin email, applied only when Rauthy initialises an empty
        database. Its password comes from BOOTSTRAP_ADMIN_PASSWORD_ARGON2ID
        in `secretsEnvFile`.
      '';
    };

    database = {
      backend = lib.mkOption {
        type = lib.types.enum [
          "hiqlite"
          "postgres"
        ];
        description = ''
          Durable store. `hiqlite` is Rauthy's embedded database under
          `stateDir`; `postgres` is an external server. There is no default:
          moving between them is a one-way data migration.
        '';
      };

      postgres = {
        host = lib.mkOption {
          type = lib.types.str;
          example = "db.internal";
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 5432;
        };
        user = lib.mkOption {
          type = lib.types.str;
          description = "Role that owns the database (Rauthy runs DDL at startup).";
        };
        dbName = lib.mkOption {
          type = lib.types.str;
        };
        tls = lib.mkOption {
          type = lib.types.enum [
            "disable"
            "prefer"
            "require"
          ];
          default = "prefer";
        };
        tlsNoVerify = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Skip verification of the server certificate (self-signed server).";
        };
      };
    };

    backup.s3 = {
      enable = lib.mkEnableOption ''
        Hiqlite's scheduled backup to S3, encrypted with the active
        encryption key. The access key pair comes from HQL_S3_KEY and
        HQL_S3_SECRET in `secretsEnvFile`. A backup can only be read with
        the ENC_KEYS entry it was made with
      '';
      url = lib.mkOption {
        type = lib.types.str;
        example = "https://s3.us-east-2.amazonaws.com";
      };
      bucket = lib.mkOption {
        type = lib.types.str;
      };
      region = lib.mkOption {
        type = lib.types.str;
      };
      pathStyle = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Path-style bucket addressing (false for AWS S3).";
      };
    };

    clients = lib.mkOption {
      type = lib.types.listOf json.type;
      default = [ ];
      description = ''
        OIDC clients in Rauthy's bootstrap `clients.json` shape. When
        non-empty they are re-applied on every start (`bootstrap.reconcile`,
        Rauthy 0.38 or newer): missing clients are created, changed ones
        updated, none deleted. The list lands in the Nix store, so only
        public clients (no secret) are accepted here.
      '';
    };

    secretsEnvFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        Runtime file of secret environment variables (for example a
        sops-nix template, 0400, owned by the `rauthy` user): ENC_KEYS,
        ENC_KEY_ACTIVE, HQL_SECRET_RAFT, HQL_SECRET_API; PG_PASSWORD on
        Postgres; HQL_S3_KEY and HQL_S3_SECRET with `backup.s3`; and
        BOOTSTRAP_ADMIN_PASSWORD_ARGON2ID for the first start on an empty
        database.
      '';
    };

    settings = lib.mkOption {
      inherit (toml) type;
      default = { };
      example = lib.literalExpression ''
        {
          lifetimes.refresh_token_lifetime = "30d";
          access.peer_ip_header_name = "CF-Connecting-IP";
        }
      '';
      description = ''
        Extra non-secret config.toml content, merged over what this module
        generates. Never put a secret here.
      '';
    };

    finalSettings = lib.mkOption {
      inherit (toml) type;
      internal = true;
      readOnly = true;
      description = "The config.toml content handed to Rauthy.";
    };
  };

  config = lib.mkIf cfg.enable {
    infra-auth.rauthy.finalSettings = lib.recursiveUpdate generatedSettings cfg.settings;

    assertions = [
      {
        assertion = cfg.domain != "";
        message = "infra-auth.rauthy.domain must be set.";
      }
      {
        assertion = !(s3.enable && usesPostgres);
        message = ''
          infra-auth.rauthy.backup.s3 backs up the embedded Hiqlite database
          only. On Postgres it would upload nothing useful: back up the
          Postgres database itself (pg_dump or WAL archiving) instead.
        '';
      }
      {
        assertion = lib.all (c: (c.secret or null) == null) cfg.clients;
        message = ''
          infra-auth.rauthy.clients must not carry a secret: the list is
          written to the world-readable Nix store. Create confidential
          clients in the admin UI.
        '';
      }
    ];

    users.users.rauthy = {
      isSystemUser = true;
      group = "rauthy";
      home = cfg.stateDir;
    };
    users.groups.rauthy = { };

    systemd.services.rauthy = {
      description = "Rauthy OIDC identity provider";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        # Rauthy reads ./config.toml from its working directory unless told
        # otherwise.
        ExecStart = "${lib.getExe cfg.package} serve --config-file ${toml.generate "rauthy-config.toml" cfg.finalSettings}";
        EnvironmentFile = [
          cfg.secretsEnvFile
          # Present only while an operator restores a backup: it carries
          # HQL_BACKUP_RESTORE, which Rauthy accepts from the environment
          # alone. /run is a tmpfs, so a reboot can never replay a restore.
          "-/run/rauthy-restore.env"
        ];
        User = "rauthy";
        Group = "rauthy";
        StateDirectory = "rauthy";
        WorkingDirectory = cfg.stateDir;
        # Raft needs a graceful shutdown window; a fast kill corrupts it.
        TimeoutStopSec = 45;
        Restart = "on-failure";
        RestartSec = 5;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        ReadWritePaths = [ cfg.stateDir ];
      };
    };
  };
}
