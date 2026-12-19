{
  description = "NixOS modules shared across Aydin's infrastructure repositories";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      alloyConfigurationFor =
        shipperSettings:
        (nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.observability-shipper
            {
              networking.hostName = "check";
              system.stateVersion = "26.05";
              services.observabilityShipper = {
                enable = true;
              }
              // shipperSettings;
            }
          ];
        }).config.environment.etc."alloy/config.alloy".source;

      validateAlloyConfiguration =
        name: shipperSettings:
        pkgs.runCommand "observability-shipper-${name}" { nativeBuildInputs = [ pkgs.grafana-alloy ]; } ''
          cat ${alloyConfigurationFor shipperSettings}
          alloy validate ${alloyConfigurationFor shipperSettings}
          touch $out
        '';

      sharedCompilerCache = import ./lib/shared-compiler-cache.nix;

      sharedCompilerCacheHost =
        (nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.shared-compiler-cache
            {
              networking.hostName = "check";
              system.stateVersion = "26.05";
              services.sharedCompilerCache.enable = true;
            }
          ];
        }).config;

      sharesCacheWithBuilds =
        builtins.elem sharedCompilerCache.directory sharedCompilerCacheHost.nix.settings.extra-sandbox-paths
        && builtins.any (
          rule: nixpkgs.lib.hasPrefix "d ${sharedCompilerCache.directory} " rule
        ) sharedCompilerCacheHost.systemd.tmpfiles.rules;
    in
    {
      nixosModules.observability-shipper = ./modules/observability-shipper.nix;
      nixosModules.shared-compiler-cache = ./modules/shared-compiler-cache.nix;
      nixosModules.stalwart-mail = ./modules/stalwart-mail;

      lib.sharedCompilerCache = sharedCompilerCache.forCrane;

      checks.${system} = {
        shared-compiler-cache-module =
          assert sharesCacheWithBuilds;
          pkgs.runCommand "shared-compiler-cache-module" { } "touch $out";
        shared-compiler-cache-sccache = (sharedCompilerCache.forCrane pkgs).package;
        observability-shipper-minimal = validateAlloyConfiguration "minimal" {
          tokenFile = "/run/secrets/argus-logs-metrics-ingest-token";
        };
        observability-shipper-with-scrape-targets = validateAlloyConfiguration "with-scrape-targets" {
          tokenFile = "/run/secrets/argus-logs-metrics-ingest-token";
          hostProxyMetricsAddress = "127.0.0.1:9184";
          scrapeTargets.hermes = "127.0.0.1:9185";
        };
        observability-shipper-with-authenticated-scrape-target =
          validateAlloyConfiguration "with-authenticated-scrape-target"
            {
              tokenFile = "/run/secrets/argus-logs-metrics-ingest-token";
              scrapeTargets.stalwart = {
                address = "127.0.0.1:8080";
                metricsPath = "/metrics/prometheus";
                basicAuth = {
                  username = "metrics";
                  passwordFile = "/var/lib/stalwart/metrics-password";
                };
              };
            };
        observability-shipper-with-otlp = validateAlloyConfiguration "with-otlp" {
          tokenFile = "/run/secrets/argus-logs-metrics-ingest-token";
          otlpReceiverAddress = "127.0.0.1:4318";
          otlpUnits = [
            "hermes-server.service"
            "hermes-mailer-inventory.service"
          ];
        };
      };

      formatter.${system} = pkgs.nixfmt-tree;

      devShells.${system}.default = pkgs.mkShell { packages = [ pkgs.nixfmt ]; };
    };
}
