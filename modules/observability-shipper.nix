{ config, lib, ... }:

let
  shipper = config.services.observabilityShipper;

  tokenCredentialName = "ingest-token";
  tokenCredentialPath = "/run/credentials/alloy.service/${tokenCredentialName}";

  serviceUnitPattern = ''.+\.service'';
  terminalColorPattern = ''(\x1b\[[0-9;]*m)'';
  tracingLinePattern = ''^\d{4}-\d{2}-\d{2}T\S+Z\s+(?P<level>TRACE|DEBUG|INFO|WARN|ERROR)\s+(?P<message>.*)$'';
  journalJob = "systemd-journal";
  journalSelector = ''{job="${journalJob}"}'';
  jsonLinePattern = ''^\\{'';

  defaultMetricsPath = "/metrics";

  scrapePasswordCredentialName = name: "scrape-${name}-password";

  scrapeBasicAuthBlock =
    name: target:
    lib.optionalString (target.basicAuth != null) ''
      basic_auth {
        username      = "${target.basicAuth.username}"
        password_file = "/run/credentials/alloy.service/${scrapePasswordCredentialName name}"
      }
    '';

  scrapeTarget = name: target: ''
    prometheus.scrape "${name}" {
      job_name        = "${name}"
      targets         = [{ "__address__" = "${target.address}" }]
      metrics_path    = "${target.metricsPath}"
      forward_to      = [prometheus.remote_write.argus.receiver]
      scrape_interval = "${toString shipper.scrapeIntervalSeconds}s"
      ${scrapeBasicAuthBlock name target}
    }
  '';

  scrapeTargets =
    shipper.scrapeTargets
    // lib.optionalAttrs (shipper.hostProxyMetricsAddress != null) {
      host_proxy = {
        address = shipper.hostProxyMetricsAddress;
        metricsPath = defaultMetricsPath;
        basicAuth = null;
      };
    };

  scrapePasswordCredentials = lib.mapAttrsToList (
    name: target: "${scrapePasswordCredentialName name}:${target.basicAuth.passwordFile}"
  ) (lib.filterAttrs (_: target: target.basicAuth != null) scrapeTargets);

  basicAuthType = lib.types.submodule {
    options = {
      username = lib.mkOption {
        type = lib.types.strMatching "[^\"\\\\]+";
        description = "Username sent with every scrape.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.str;
        description = ''
          Path to the password. systemd reads it as root and hands it to Alloy
          as a credential, so it can be owned by the scraped service.
        '';
      };
    };
  };

  scrapeTargetType = lib.types.coercedTo lib.types.str (address: { inherit address; }) (
    lib.types.submodule {
      options = {
        address = lib.mkOption {
          type = lib.types.str;
          example = "127.0.0.1:9185";
          description = "host:port of the endpoint.";
        };
        metricsPath = lib.mkOption {
          type = lib.types.strMatching "/[^\"[:space:]]*";
          default = defaultMetricsPath;
          description = "Path the endpoint serves its metrics on.";
        };
        basicAuth = lib.mkOption {
          type = lib.types.nullOr basicAuthType;
          default = null;
          description = "Credentials for an endpoint that requires HTTP basic authentication.";
        };
      };
    }
  );

  alloyConfiguration = ''
    loki.relabel "journal" {
      forward_to = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }
      ${journalDropRule}
    }

    loki.source.journal "system" {
      forward_to    = [loki.process.tracing.receiver]
      relabel_rules = loki.relabel.journal.rules
      max_age       = "12h"
      labels        = { job = "${journalJob}" }
    }

    loki.process "tracing" {
      forward_to = [loki.write.argus.receiver]

      stage.match {
        selector = `${journalSelector} |~ "${jsonLinePattern}"`

        stage.json {
          expressions = { level = "" }
        }

        stage.structured_metadata {
          values = { level = "" }
        }
      }

      stage.match {
        selector = `${journalSelector} !~ "${jsonLinePattern}"`

        stage.replace {
          expression = `${terminalColorPattern}`
          replace    = ""
        }

        stage.regex {
          expression = `${tracingLinePattern}`
        }

        stage.structured_metadata {
          values = { level = "" }
        }

        stage.output {
          source = "message"
        }
      }
    }

    loki.write "argus" {
      endpoint {
        url               = "${shipper.logsEndpoint}"
        bearer_token_file = "${tokenCredentialPath}"
      }
    }

    prometheus.exporter.unix "node" {
      enable_collectors = ["systemd"]

      systemd {
        unit_include = `${serviceUnitPattern}`
      }
    }

    prometheus.scrape "node" {
      targets         = prometheus.exporter.unix.node.targets
      forward_to      = [prometheus.remote_write.argus.receiver]
      scrape_interval = "${toString shipper.scrapeIntervalSeconds}s"
    }

    ${lib.concatStrings (lib.mapAttrsToList scrapeTarget scrapeTargets)}
    prometheus.remote_write "argus" {
      endpoint {
        url               = "${shipper.metricsEndpoint}"
        bearer_token_file = "${tokenCredentialPath}"
      }
    }
    ${otlpConfiguration}
  '';

  otlpConfiguration = lib.optionalString (shipper.otlpReceiverAddress != null) ''
    local.file "ingest_token" {
      filename  = "${tokenCredentialPath}"
      is_secret = true
    }

    otelcol.auth.bearer "argus" {
      token = string.trim_space(convert.nonsensitive(local.file.ingest_token.content))
    }

    otelcol.receiver.otlp "local" {
      http {
        endpoint = "${shipper.otlpReceiverAddress}"
      }

      output {
        logs = [otelcol.processor.batch.argus.input]
      }
    }

    otelcol.processor.batch "argus" {
      output {
        logs = [otelcol.exporter.otlphttp.argus.input]
      }
    }

    otelcol.exporter.otlphttp "argus" {
      client {
        endpoint = "${shipper.otlpLogsEndpoint}"
        auth     = otelcol.auth.bearer.argus.handler
      }
    }
  '';

  journalDropRule = lib.optionalString (shipper.otlpUnits != [ ]) ''
    rule {
      source_labels = ["__journal__systemd_unit"]
      regex         = `${lib.concatMapStringsSep "|" lib.escapeRegex shipper.otlpUnits}`
      action        = "drop"
    }
  '';

  hostProxyMetricsAddress =
    if config.services.hostProxy.enable or false then
      config.services.hostProxy.metricsAddress
    else
      null;
in
{
  options.services.observabilityShipper = {
    enable = lib.mkEnableOption "shipping this host's journal and metrics to argus with Grafana Alloy";

    tokenFile = lib.mkOption {
      type = lib.types.str;
      example = lib.literalExpression ''config.sops.secrets."argus-logs-metrics-ingest-token".path'';
      description = ''
        Path to this host's bearer token for the argus ingest endpoints. Argus
        maps the token to this host's tenant, so the token is the host's whole
        identity: nothing the host labels itself is trusted. systemd reads the
        file as root and hands it to Alloy as a credential, because Alloy runs
        under DynamicUser and cannot own it.
      '';
    };

    logsEndpoint = lib.mkOption {
      type = lib.types.str;
      default = "https://logs.aksel.biz/loki/api/v1/push";
      description = "Loki push endpoint on argus.";
    };

    metricsEndpoint = lib.mkOption {
      type = lib.types.str;
      default = "https://metrics.aksel.biz/api/v1/push";
      description = "Mimir remote-write endpoint on argus.";
    };

    hostProxyMetricsAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = hostProxyMetricsAddress;
      defaultText = lib.literalMD "`services.hostProxy.metricsAddress` when host-proxy is enabled, otherwise null";
      example = "127.0.0.1:9184";
      description = ''
        Address of the local host-proxy metrics endpoint to scrape and forward
        alongside the machine metrics. Null skips it.
      '';
    };

    scrapeTargets = lib.mkOption {
      type = lib.types.attrsOf scrapeTargetType;
      default = { };
      example = lib.literalExpression ''
        {
          hermes = "127.0.0.1:9185";
          stalwart = {
            address = "127.0.0.1:8080";
            metricsPath = "/metrics/prometheus";
            basicAuth = {
              username = "metrics";
              passwordFile = "/var/lib/stalwart/metrics-password";
            };
          };
        }
      '';
      description = ''
        Local Prometheus endpoints to scrape and forward, keyed by a name made of
        letters, digits and underscores, such as an application serving its own
        metrics on loopback. A plain address is scraped at /metrics without
        credentials.
      '';
    };

    otlpReceiverAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "127.0.0.1:4318";
      description = ''
        Loopback address where Alloy accepts OTLP/HTTP logs from this host's
        applications and forwards them to Loki on argus with the host's token.
        Null runs no receiver.
      '';
    };

    otlpLogsEndpoint = lib.mkOption {
      type = lib.types.str;
      default = "https://logs.aksel.biz/otlp";
      description = "Loki OTLP endpoint on argus. The exporter appends /v1/logs.";
    };

    otlpUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "hermes-server.service" ];
      description = ''
        Units that send their logs over OTLP. Their journal lines are not
        shipped, so Loki gets each event once. The journal on this host keeps
        them.
      '';
    };

    scrapeIntervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "How often to scrape this host's metrics.";
    };
  };

  config = lib.mkIf shipper.enable {
    assertions = [
      {
        assertion =
          !(scrapeTargets ? node)
          && lib.all (name: builtins.match "[A-Za-z0-9_]+" name != null) (lib.attrNames scrapeTargets);
        message = "services.observabilityShipper.scrapeTargets names must be letters, digits and underscores, and not node, which names the machine metrics.";
      }
      {
        assertion = shipper.otlpUnits == [ ] || shipper.otlpReceiverAddress != null;
        message = "services.observabilityShipper.otlpUnits stops shipping those units' journal lines, so it needs otlpReceiverAddress to receive their logs instead.";
      }
    ];

    services.alloy.enable = true;

    environment.etc."alloy/config.alloy".text = alloyConfiguration;

    systemd.services.alloy.serviceConfig.LoadCredential = [
      "${tokenCredentialName}:${shipper.tokenFile}"
    ]
    ++ scrapePasswordCredentials;
  };
}
