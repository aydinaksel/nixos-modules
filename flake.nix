{
  description = "NixOS modules shared across Aydin's infrastructure repositories";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      phoneSystemExamples = import ./modules/phone-system/examples.nix { inherit pkgs; };

      phoneSystemFor =
        phoneSystemSettings:
        (nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.phone-system
            {
              networking.hostName = "check";
              system.stateVersion = "26.05";
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "/dev/null";
                fsType = "ext4";
              };
              security.acme = {
                acceptTerms = true;
                defaults.email = "certs@example.com";
              };
              services.phoneSystem = phoneSystemSettings;
            }
          ];
        }).config;

      phoneSystemCheck =
        name: phoneSystemSettings:
        let
          host = phoneSystemFor phoneSystemSettings;
          etc = host.environment.etc;
        in
        pkgs.runCommand "phone-system-${name}" { } ''
          mkdir -p "$out"
          cp ${etc."asterisk/extensions.conf".source} "$out/extensions.conf"
          cp ${etc."asterisk/pjsip.conf".source} "$out/pjsip.conf"
          cp ${etc."asterisk/voicemail.conf".source} "$out/voicemail.conf"
          echo ${toString host.systemd.services.asterisk.serviceConfig.ExecStartPre} > "$out/secrets-script"
          echo ${host.systemd.services.phone-extension-passwords.serviceConfig.ExecStart} > "$out/passwords-script"
          printf '%s' ${pkgs.lib.escapeShellArg host.networking.firewall.extraCommands} > "$out/firewall"
        '';

      phoneSystemLoads =
        name: phoneSystemSettings:
        let
          host = phoneSystemFor phoneSystemSettings;
          asterisk = host.services.asterisk.package;
          configurationFiles = pkgs.lib.filterAttrs (
            path: _: pkgs.lib.hasPrefix "asterisk/" path
          ) host.environment.etc;
          copyConfiguration = pkgs.lib.concatStrings (
            pkgs.lib.mapAttrsToList (path: file: ''
              if [ -e ${file.source} ]; then
                cp ${file.source} "$root/etc/${pkgs.lib.removePrefix "asterisk/" path}"
              fi
            '') configurationFiles
          );
          extensions = pkgs.lib.concatMap (company: pkgs.lib.attrNames company.extensions) (
            pkgs.lib.attrValues phoneSystemSettings.companies
          );
          tokens = pkgs.lib.concatMapStrings (
            companyName: "TELNYX_TOKEN_${pkgs.lib.toUpper companyName}=checktoken0000\n"
          ) (pkgs.lib.attrNames phoneSystemSettings.companies);
        in
        pkgs.runCommand "phone-system-${name}-loads"
          {
            nativeBuildInputs = [
              asterisk
              pkgs.openssl
            ];
          }
          ''
            root="$TMPDIR/asterisk"
            mkdir -p "$root"/{etc,run,log,spool,lib,database,keys/keys,agi}
            ${copyConfiguration}
            chmod u+w "$root"/etc/*
            sed -i "s|/run/asterisk|$root/run|g" "$root"/etc/*.conf

            cat > "$root/etc/asterisk.conf" <<CONF
            [directories]
            astetcdir => $root/etc
            astmoddir => ${asterisk}/lib/asterisk/modules
            astvarlibdir => $root/lib
            astdbdir => $root/database
            astkeydir => $root/keys
            astdatadir => ${asterisk}/var/lib/asterisk
            astagidir => $root/agi
            astspooldir => $root/spool
            astrundir => $root/run
            astlogdir => $root/log
            astsbindir => ${asterisk}/sbin
            CONF

            openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=check \
              -keyout "$root/key.pem" -out "$root/certificate.pem" 2>/dev/null
            for transport in phones:15161 telnyx:15162; do
              printf '[transport-%s]\ntype=transport\nprotocol=tls\nbind=127.0.0.1:%s\ncert_file=%s\npriv_key_file=%s\nmethod=tlsv1_2\n\n' \
                "''${transport%%:*}" "''${transport##*:}" "$root/certificate.pem" "$root/key.pem" >> "$root/run/pjsip-transports.conf"
            done
            for extension in ${toString extensions}; do
              printf '[extension-%s]\ntype=auth\nauth_type=userpass\nusername=%s\npassword=check\n\n' \
                "$extension" "$extension" >> "$root/run/pjsip-secrets.conf"
            done
            printf '%s' ${pkgs.lib.escapeShellArg tokens} > "$root/run/telnyx-tokens.conf"

            asterisk -C "$root/etc/asterisk.conf" -f -n -q > "$root/console.log" 2>&1 &
            for attempt in $(seq 1 60); do
              asterisk -C "$root/etc/asterisk.conf" -rx "core waitfullybooted" > /dev/null 2>&1 && break
              sleep 0.5
            done

            run() { asterisk -C "$root/etc/asterisk.conf" -rx "$1"; }
            run "dialplan show" > "$root/dialplan"
            run "pjsip show endpoints" > "$root/endpoints"
            run "dialplan show globals" > "$root/globals"
            run "core stop now" || true
            wait || true

            fail() { echo "$1"; echo "--- console"; cat "$root/console.log"; exit 1; }
            grep -q "Context 'from-telnyx'" "$root/dialplan" || fail "from-telnyx did not load"
            ${pkgs.lib.concatMapStrings (companyName: ''
              grep -q "Context 'inbound-${companyName}'" "$root/dialplan" || fail "inbound-${companyName} did not load"
              grep -q "Context 'outbound-${companyName}'" "$root/dialplan" || fail "outbound-${companyName} did not load"
              grep -q "TELNYX_TOKEN_${pkgs.lib.toUpper companyName}=checktoken0000" "$root/globals" || fail "the ${companyName} token did not load"
            '') (pkgs.lib.attrNames phoneSystemSettings.companies)}
            grep -q "Endpoint:  telnyx" "$root/endpoints" || fail "the telnyx endpoint did not load"
            for extension in ${toString extensions}; do
              grep -q "Endpoint:  $extension/" "$root/endpoints" || fail "extension $extension did not load"
            done
            if grep -E "ERROR\[" "$root/console.log"; then
              fail "Asterisk reported errors"
            fi
            mkdir -p "$out"
            cp "$root"/{dialplan,endpoints,console.log} "$out/"
          '';

      phoneSystemRunsUnderSystemd = pkgs.testers.runNixOSTest {
        name = "phone-system-runs-under-systemd";
        nodes.server =
          { lib, ... }:
          let
            domain = phoneSystemExamples.twoCompaniesInTheUnitedStates.domain;
            certificateDirectory = "/var/lib/acme/${domain}";
          in
          {
            imports = [ self.nixosModules.phone-system ];
            networking.defaultGateway = {
              address = "192.168.1.254";
              interface = "eth1";
            };
            services.phoneSystem = lib.mkMerge [
              phoneSystemExamples.twoCompaniesInTheUnitedStates
              {
                companies.kemset.telnyxTokenFile = lib.mkForce "/etc/secrets-for-test/telnyx-token-kemset";
                companies.thermalith.telnyxTokenFile = lib.mkForce "/etc/secrets-for-test/telnyx-token-thermalith";
                voicemailEmail.passwordFile = lib.mkForce "/etc/secrets-for-test/smtp-password";
              }
            ];
            security.acme = {
              acceptTerms = true;
              defaults.email = "certs@example.com";
            };
            systemd.services."acme-${domain}" = lib.mkForce {
              wantedBy = [ "multi-user.target" ];
              path = [ pkgs.openssl ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              script = ''
                mkdir -p ${certificateDirectory}
                openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=${domain} \
                  -keyout ${certificateDirectory}/key.pem -out ${certificateDirectory}/fullchain.pem
                chgrp -R asterisk ${certificateDirectory}
                chmod -R g+rX ${certificateDirectory}
              '';
            };
            environment.etc = {
              "secrets-for-test/telnyx-token-kemset".text = "checktokenkemset0000";
              "secrets-for-test/telnyx-token-thermalith".text = "checktokenthermalith";
              "secrets-for-test/smtp-password".text = "check";
            };
          };
        testScript = ''
          def asterisk(command):
              return server.succeed(f"asterisk -C /etc/asterisk/asterisk.conf -rx '{command}'")

          def loads_everything():
              endpoints = asterisk("pjsip show endpoints")
              for endpoint in ["telnyx", "101/", "102/", "201/"]:
                  assert f"Endpoint:  {endpoint}" in endpoints, f"{endpoint} did not load:\n{endpoints}"
              globals_ = asterisk("dialplan show globals")
              assert "TELNYX_TOKEN_KEMSET=checktokenkemset0000" in globals_, globals_
              assert "TELNYX_TOKEN_THERMALITH=checktokenthermalith" in globals_, globals_
              dialplan = asterisk("dialplan show")
              for context in ["from-telnyx", "inbound-kemset", "outbound-thermalith"]:
                  assert f"Context '{context}'" in dialplan, f"{context} did not load"
              address = server.succeed("ip -4 route get 1.1.1.1 | awk '{for (field = 1; field <= NF; field++) if ($field == \"src\") print $(field + 1)}'").strip()
              server.wait_for_open_port(5161, address, timeout=30)
              server.wait_for_open_port(5162, address, timeout=30)

          server.wait_for_unit("asterisk.service")
          server.wait_until_succeeds("asterisk -C /etc/asterisk/asterisk.conf -rx 'core waitfullybooted'")
          server.succeed("test $(stat -c %U /run/asterisk) = asterisk")
          server.succeed("test $(stat -c %U /run/asterisk/telnyx-tokens.conf) = asterisk")
          server.succeed("test $(stat -c %a /var/lib/asterisk-extension-passwords) = 750")
          loads_everything()

          server.succeed("systemctl reload asterisk.service")
          loads_everything()
          server.succeed("test $(stat -c %U /run/asterisk/pjsip-secrets.conf) = asterisk")

          server.fail("journalctl -u asterisk.service | grep -E 'does not exist|Permission denied|ERROR\\['")
        '';
      };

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
      nixosModules.phone-system = ./modules/phone-system;

      lib.sharedCompilerCache = sharedCompilerCache.forCrane;

      checks.${system} = {
        phone-system-runs-under-systemd = phoneSystemRunsUnderSystemd;
        phone-system-two-companies-in-the-united-states-loads = phoneSystemLoads "two-companies-in-the-united-states" phoneSystemExamples.twoCompaniesInTheUnitedStates;
        phone-system-one-company-in-the-united-kingdom-loads = phoneSystemLoads "one-company-in-the-united-kingdom" phoneSystemExamples.oneCompanyInTheUnitedKingdom;
        phone-system-two-companies-in-the-united-states = phoneSystemCheck "two-companies-in-the-united-states" phoneSystemExamples.twoCompaniesInTheUnitedStates;
        phone-system-one-company-in-the-united-kingdom = phoneSystemCheck "one-company-in-the-united-kingdom" phoneSystemExamples.oneCompanyInTheUnitedKingdom;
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
