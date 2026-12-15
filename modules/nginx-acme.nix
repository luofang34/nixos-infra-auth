{
  config,
  lib,
  ...
}:

# nginx terminates TLS for the identity provider and forwards to its
# loopback listener. The certificate comes from ACME: DNS-01 when
# `dns01.provider` is set (no inbound port 80 needed, works behind a CDN),
# HTTP-01 otherwise.

let
  cfg = config.infra-auth.acme;
  inherit (config.infra-auth) rauthy;
  usesDns01 = cfg.dns01.provider != null;

  proxy = {
    proxyPass = cfg.upstream;
    proxyWebsockets = true;
  };
in
{
  options.infra-auth.acme = {
    enable = lib.mkEnableOption "nginx + ACME in front of the identity provider";

    email = lib.mkOption {
      type = lib.types.str;
      example = "ops@example.com";
      description = "Contact address registered with the ACME account.";
    };

    domain = lib.mkOption {
      type = lib.types.str;
      default = rauthy.domain;
      defaultText = lib.literalExpression "config.infra-auth.rauthy.domain";
      description = "FQDN the certificate and the virtual host are issued for.";
    };

    upstream = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString rauthy.port}";
      defaultText = lib.literalExpression ''"http://127.0.0.1:<infra-auth.rauthy.port>"'';
      description = "Loopback address nginx forwards to.";
    };

    dns01 = {
      provider = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "cloudflare";
        description = "lego DNS provider for the DNS-01 challenge; null selects HTTP-01.";
      };

      credentialFiles = lib.mkOption {
        type = lib.types.attrsOf lib.types.path;
        default = { };
        example = lib.literalExpression ''
          { CLOUDFLARE_DNS_API_TOKEN_FILE = config.sops.secrets."cloudflare-dns-token".path; }
        '';
        description = "Provider credentials as runtime file paths, never literals.";
      };

      resolver = lib.mkOption {
        type = lib.types.str;
        default = "1.1.1.1:53";
        description = "Resolver lego uses to check record propagation.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    security.acme = {
      acceptTerms = true;
      defaults.email = cfg.email;
      certs.${cfg.domain} = lib.mkIf usesDns01 {
        dnsProvider = cfg.dns01.provider;
        inherit (cfg.dns01) credentialFiles;
        dnsResolver = cfg.dns01.resolver;
        dnsPropagationCheck = true;
        group = "nginx";
        reloadServices = [ "nginx.service" ];
      };
    };

    services.nginx = {
      enable = true;
      recommendedTlsSettings = true;
      recommendedProxySettings = true;
      recommendedOptimisation = true;
      recommendedGzipSettings = true;
      virtualHosts.${cfg.domain} = {
        forceSSL = true;
        enableACME = !usesDns01;
        useACMEHost = lib.mkIf usesDns01 cfg.domain;
        locations = {
          "/" = proxy;
        }
        // lib.optionalAttrs (rauthy.adminAllowFrom != [ ]) {
          "/auth/v1/admin" = proxy // {
            extraConfig = lib.concatMapStrings (a: "allow ${a};\n") rauthy.adminAllowFrom + "deny all;\n";
          };
        };
      };
    };

    assertions = [
      {
        assertion = cfg.email != "";
        message = "infra-auth.acme.email must be set when ACME is enabled.";
      }
      {
        assertion = cfg.domain != "";
        message = "infra-auth.acme.domain must be set when ACME is enabled.";
      }
    ];
  };
}
