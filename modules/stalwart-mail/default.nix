{
  config,
  pkgs,
  lib,
  ...
}:

let
  settings = config.services.stalwartMail;
  mailboxes = import ./directory.nix settings.mailboxes;
  inherit (mailboxes)
    primaryDomain
    domains
    userMailboxes
    externalMailboxes
    sharedMailboxes
    sharedMailboxesFor
    sendingAddressesFor
    localPartOf
    domainOf
    ;
  mailHostname = "mail.${primaryDomain}";
  administratorContact = "certs@${primaryDomain}";

  stateDirectory = "/var/lib/stalwart";
  dataDirectory = "${stateDirectory}/v1";
  configurationFile = "/etc/stalwart/config.json";
  cacheDirectory = "/var/cache/stalwart-apply";
  applicationsDirectory = "${stateDirectory}/apps";

  smtpPort = 25;
  submissionsPort = 465;
  imapsPort = 993;
  httpsPort = 443;
  managementPort = 8080;
  managementUrl = "http://127.0.0.1:${toString managementPort}";
  managementUser = "admin";

  administratorSecretFile = settings.administratorSecretFile;
  cloudflareTokenFile = settings.cloudflareTokenFile;

  relayHostname = "email-smtp.${settings.relay.region}.amazonaws.com";
  relayRouteName = "amazon-ses";
  localRouteName = "local";

  oneDayMilliseconds = 86400000;
  sevenDaysMilliseconds = 604800000;
  thirtyDaysMilliseconds = 2592000000;
  managementReadyTimeoutSeconds = 120;

  webInterfaceVersion = "2.1.3";

  metricsUsername = "metrics";
  metricsPath = "/metrics/prometheus";
  metricsPasswordFile = "${stateDirectory}/metrics-password";
  metricsPasswordBytes = 32;

  stalwartPackage = settings.package;
  stalwartCliPackage = settings.cliPackage;

  toSet = values: lib.genAttrs values (_: true);

  banRate = count: {
    inherit count;
    period = oneDayMilliseconds;
  };

  dataStore = {
    "@type" = "RocksDb";
    path = dataDirectory;
  };

  blobStore = {
    "@type" = "S3";
    inherit (settings.blobStore) bucket region;
    accessKeyId = {
      "@type" = "Value";
      value = settings.blobStore.accessKeyId;
    };
    secretKey = {
      "@type" = "File";
      filePath = settings.blobStore.secretKeyFile;
    };
  };

  acmeProvider = {
    description = "Let's Encrypt";
    directory = "https://acme-v02.api.letsencrypt.org/directory";
    contact = toSet [ administratorContact ];
    challengeType = "Dns01";
  };

  cloudflareDnsServer = {
    "@type" = "Cloudflare";
    description = "Cloudflare";
    secret = {
      "@type" = "File";
      filePath = cloudflareTokenFile;
    };
  };

  domainIdOf = domainName: "dom-${builtins.head (lib.splitString "." domainName)}";

  domainReference = domainName: "#${domainIdOf domainName}";

  accountKeyOf = address: "${localPartOf address}-${domainIdOf (domainOf address)}";

  groupIdOf = address: "group-${accountKeyOf address}";

  mailDomainObject = domainName: {
    name = domainName;
    certificateManagement = {
      "@type" = "Automatic";
      acmeProviderId = "#acme-letsencrypt";
      subjectAlternativeNames = toSet [
        "mail"
        "mta-sts"
        "autoconfig"
        "autodiscover"
      ];
    };
    dkimManagement = {
      "@type" = "Automatic";
    };
    dnsManagement = {
      "@type" = "Automatic";
      dnsServerId = "#dns-cloudflare";
      publishRecords = toSet [
        "mx"
        "spf"
        "dmarc"
        "dkim"
        "mtaSts"
        "tlsRpt"
        "srv"
        "caa"
        "autoConfig"
        "autoConfigLegacy"
        "autoDiscover"
      ];
    };
    subAddressing = {
      "@type" = "Enabled";
    };
  };

  domainsById = domainObject: lib.listToAttrs (map (domainName: {
    name = domainIdOf domainName;
    value = domainObject domainName;
  }) domains);

  mailDomains = domainsById mailDomainObject;

  aliasesOf = address: mailbox: lib.listToAttrs (lib.imap0 (index: domainName: {
    name = toString index;
    value = {
      name = localPartOf address;
      domainId = domainReference domainName;
    };
  }) mailbox.aliasDomains);

  accountIdentity = address: mailbox: {
    name = localPartOf address;
    domainId = domainReference (domainOf address);
    description = mailbox.fullName;
    aliases = aliasesOf address mailbox;
  };

  sharedAccounts = lib.mapAttrs' (address: mailbox: {
    name = groupIdOf address;
    value = accountIdentity address mailbox // { "@type" = "Group"; };
  }) sharedMailboxes;

  userAccount = address: mailbox: {
    name = "account-${accountKeyOf address}";
    value = accountIdentity address mailbox // {
      "@type" = "User";
      memberGroupIds = toSet (map (shared: "#${groupIdOf shared}")
        (sharedMailboxesFor address));
    };
  };

  permissionNames = families: actions:
    lib.concatMap (family: map (action: "${family}${action}") actions) families;

  externalMailboxDisabledPermissions =
    permissionNames [
      "sysApiKey"
      "sysPasskey"
      "sysMailRule"
      "sysMaskedEmail"
      "sysPublicKey"
      "jmapSieveScript"
      "jmapVacationResponse"
    ] [ "Create" "Update" "Destroy" ]
    ++ permissionNames [ "sieve" ] [ "PutScript" "SetActive" "DeleteScript" "RenameScript" ]
    ++ [ "sysAccountPasswordUpdate" "sysAccountSettingsUpdate" ];

  externalAccount = address: mailbox:
    let
      account = userAccount address (mailbox // { aliasDomains = [ ]; });
    in
    account // {
      value = account.value // {
        permissions = {
          "@type" = "Merge";
          enabledPermissions = { };
          disabledPermissions = toSet externalMailboxDisabledPermissions;
        };
      };
    };

  userAccounts = lib.mapAttrs' userAccount userMailboxes
    // lib.mapAttrs' externalAccount externalMailboxes;

  quoted = value: "'${value}'";

  anyOf = conditions: lib.concatStringsSep " || " conditions;

  isLogin = address: "authenticated_as == ${quoted address}";

  isSender = address: "sender == ${quoted address}";

  senderRestriction = address: {
    "if" = isLogin address;
    "then" = anyOf (map isSender (sendingAddressesFor address));
  };

  matchEachExternalMailbox = rule: lib.listToAttrs (lib.imap0 (index: address: {
    name = toString index;
    value = rule address;
  }) (lib.attrNames externalMailboxes));

  defaultSenderAllowed = "!is_empty(authenticated_as) || !key_exists('spam-block', sender_domain)";

  senderAllowed = {
    match = matchEachExternalMailbox senderRestriction;
    "else" = defaultSenderAllowed;
  };

  relayingAllowed = {
    match = { };
    "else" = "!is_empty(authenticated_as)";
  };

  countedPerRecipient = condition: "${condition} && !is_empty(rcpt)";

  dailyRecipientLimits = lib.mapAttrs' (address: mailbox: {
    name = "throttle-${accountKeyOf address}-daily-recipients";
    value = {
      enable = true;
      description = "Daily recipient limit for ${address}";
      key = toSet [ "authenticatedAs" ];
      match = {
        match = { };
        "else" = countedPerRecipient (isLogin address);
      };
      rate = {
        count = mailbox.dailyRecipientLimit;
        period = oneDayMilliseconds;
      };
    };
  }) externalMailboxes;

  webInterface = {
    description = "Stalwart Web Interface";
    enable = true;
    resourceUrl = "https://github.com/stalwartlabs/webui/releases/download/v${webInterfaceVersion}/webui.zip";
    urlPrefix = toSet [ "/admin" "/account" ];
    unpackDirectory = applicationsDirectory;
    autoUpdateInterval = thirtyDaysMilliseconds;
  };

  networkListeners = {
    smtp = {
      name = "smtp";
      bind = toSet [ "[::]:${toString smtpPort}" ];
      protocol = "smtp";
      implicitTls = false;
    };
    submissions = {
      name = "submissions";
      bind = toSet [ "[::]:${toString submissionsPort}" ];
      protocol = "smtp";
      implicitTls = true;
    };
    imaps = {
      name = "imaps";
      bind = toSet [ "[::]:${toString imapsPort}" ];
      protocol = "imap";
      implicitTls = true;
    };
    https = {
      name = "https";
      bind = toSet [ "[::]:${toString httpsPort}" ];
      protocol = "http";
      implicitTls = true;
    };
    management = {
      name = "management";
      bind = toSet [ "127.0.0.1:${toString managementPort}" ];
      protocol = "http";
      useTls = false;
    };
  };

  tracers = {
    stdout = {
      "@type" = "Stdout";
      level = "info";
    };
  };

  security = {
    authBanRate = banRate 50;
    authBanPeriod = oneDayMilliseconds;
    abuseBanRate = banRate 25;
    abuseBanPeriod = oneDayMilliseconds;
    loiterBanRate = banRate 100;
    loiterBanPeriod = oneDayMilliseconds;
    scanBanRate = banRate 10;
    scanBanPeriod = sevenDaysMilliseconds;
  };

  outboundRelay = {
    "@type" = "Relay";
    name = relayRouteName;
    description = "Amazon SES outbound relay";
    host = relayHostname;
    inherit (settings.relay) port implicitTls;
    protocol = "smtp";
    allowInvalidCerts = false;
    authUsername = settings.relay.username;
    authSecret = {
      "@type" = "File";
      filePath = settings.relay.passwordFile;
    };
  };

  outboundStrategy = {
    route = {
      match."0" = {
        "if" = "is_local_domain(rcpt_domain)";
        "then" = "'${localRouteName}'";
      };
      "else" = "'${relayRouteName}'";
    };
  };

  neverSign = {
    match = { };
    "else" = "false";
  };

  disableDkimSigning = object: properties: {
    "@type" = "update";
    inherit object;
    value = lib.genAttrs properties (_: neverSign);
  };

  relaySignsOutboundMail = [
    (disableDkimSigning "MtaStageData" [ "dkimSignDomain" ])
    (disableDkimSigning "SieveUserInterpreter" [ "dkimSignDomain" ])
    (disableDkimSigning "SieveSystemInterpreter" [ "dkimSignDomain" ])
    (disableDkimSigning "DsnReportSettings" [ "dkimSignDomain" ])
    (disableDkimSigning "DkimReportSettings" [ "dkimSignDomain" ])
    (disableDkimSigning "SpfReportSettings" [ "dkimSignDomain" ])
    (disableDkimSigning "TlsReportSettings" [ "dkimSignDomain" ])
    (disableDkimSigning "DmarcReportSettings" [
      "aggregateDkimSignDomain"
      "failureDkimSignDomain"
    ])
  ];

  advertisedService = {
    hostname = mailHostname;
    cleartext = false;
  };

  systemSettings = {
    defaultHostname = mailHostname;
    defaultDomainId = domainReference primaryDomain;
    mailExchangers."0" = {
      hostname = mailHostname;
      priority = 10;
    };
    services = {
      smtp = advertisedService;
      imap = advertisedService;
      jmap = advertisedService;
      caldav = advertisedService;
      carddav = advertisedService;
      webdav = advertisedService;
    };
  };

  metricsSettings = {
    prometheus = {
      "@type" = "Enabled";
      authUsername = metricsUsername;
      authSecret = {
        "@type" = "File";
        filePath = metricsPasswordFile;
      };
    };
  };

  createMetricsPassword = pkgs.writeShellApplication {
    name = "stalwart-create-metrics-password";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if [ -s ${metricsPasswordFile} ]; then
        exit 0
      fi
      install -d -o stalwart -g stalwart -m 0750 ${stateDirectory}
      umask 077
      head -c ${toString metricsPasswordBytes} /dev/urandom | base64 --wrap=0 > ${metricsPasswordFile}.new
      chown stalwart:stalwart ${metricsPasswordFile}.new
      mv ${metricsPasswordFile}.new ${metricsPasswordFile}
    '';
  };

  plan = [
    {
      "@type" = "update";
      object = "BlobStore";
      value = blobStore;
    }
    {
      "@type" = "upsert";
      object = "AcmeProvider";
      matchOn = [ "directory" ];
      value."acme-letsencrypt" = acmeProvider;
    }
    {
      "@type" = "upsert";
      object = "DnsServer";
      matchOn = [ "description" ];
      value."dns-cloudflare" = cloudflareDnsServer;
    }
    {
      "@type" = "upsert";
      object = "Domain";
      matchOn = [ "name" ];
      value = mailDomains;
    }
    {
      "@type" = "upsert";
      object = "Account";
      matchOn = [ "name" "domainId" ];
      value = sharedAccounts;
    }
    {
      "@type" = "upsert";
      object = "Account";
      matchOn = [ "name" "domainId" ];
      value = userAccounts;
    }
    {
      "@type" = "upsert";
      object = "Application";
      matchOn = [ "description" ];
      value."app-web-interface" = webInterface;
    }
    {
      "@type" = "reconcile";
      object = "NetworkListener";
      matchOn = [ "name" ];
      value = networkListeners;
    }
    {
      "@type" = "reconcile";
      object = "Tracer";
      matchOn = [ "@type" ];
      value = tracers;
    }
    {
      "@type" = "upsert";
      object = "MtaRoute";
      matchOn = [ "name" ];
      value."route-${relayRouteName}" = outboundRelay;
    }
    {
      "@type" = "update";
      object = "MtaOutboundStrategy";
      value = outboundStrategy;
    }
    {
      "@type" = "update";
      object = "Metrics";
      value = metricsSettings;
    }
    {
      "@type" = "update";
      object = "MtaStageMail";
      value.isSenderAllowed = senderAllowed;
    }
    {
      "@type" = "update";
      object = "MtaStageRcpt";
      value.allowRelaying = relayingAllowed;
    }
  ] ++ lib.optional (dailyRecipientLimits != { }) {
    "@type" = "upsert";
    object = "MtaInboundThrottle";
    matchOn = [ "description" ];
    value = dailyRecipientLimits;
  } ++ relaySignsOutboundMail ++ [
    {
      "@type" = "update";
      object = "Security";
      value = security;
    }
    {
      "@type" = "update";
      object = "SystemSettings";
      value = systemSettings;
    }
  ];

  manualManagement = domainName: {
    name = domainName;
    dnsManagement."@type" = "Manual";
    dkimManagement."@type" = "Manual";
    certificateManagement."@type" = "Manual";
  };

  detachDomainManagement = [
    {
      "@type" = "upsert";
      object = "Domain";
      matchOn = [ "name" ];
      value = domainsById manualManagement;
    }
  ];

  configurationJson = pkgs.writeText "stalwart-config.json"
    (builtins.toJSON dataStore);

  renderPlan = name: operations: pkgs.writeText name
    (lib.concatMapStringsSep "\n" builtins.toJSON operations + "\n");

  planFile = renderPlan "stalwart-plan.ndjson" plan;
  detachPlanFile = renderPlan "stalwart-detach-plan.ndjson" detachDomainManagement;

  startServer = pkgs.writeShellApplication {
    name = "stalwart-server";
    runtimeInputs = [ stalwartPackage ];
    text = ''
      STALWART_RECOVERY_ADMIN="${managementUser}:$(cat "${administratorSecretFile}")"
      export STALWART_RECOVERY_ADMIN

      exec stalwart --config=${configurationFile}
    '';
  };

  appliedPlanMarker = "${stateDirectory}/.applied-plan";

  applyConfiguration = pkgs.writeShellApplication {
    name = "stalwart-apply-configuration";
    runtimeInputs = [ stalwartCliPackage pkgs.systemd ];
    text = ''
      managementIsUp() {
        (exec 3<>/dev/tcp/127.0.0.1/${toString managementPort}) 2>/dev/null
      }

      waitForManagement() {
        for _ in $(seq ${toString managementReadyTimeoutSeconds}); do
          if managementIsUp; then
            return 0
          fi
          sleep 1
        done
        echo "stalwart management listener did not come up on ${managementUrl}." >&2
        echo "Check 'journalctl -u stalwart' for configuration build errors." >&2
        return 1
      }

      restartServer() {
        previousPid=$(systemctl show --property MainPID --value stalwart.service)
        systemctl --no-block restart stalwart.service
        for _ in $(seq ${toString managementReadyTimeoutSeconds}); do
          currentPid=$(systemctl show --property MainPID --value stalwart.service)
          if [ "$currentPid" != "$previousPid" ] && [ "$currentPid" != "0" ] \
            && managementIsUp; then
            return 0
          fi
          sleep 1
        done
        echo "stalwart did not come back after the post-apply restart." >&2
        return 1
      }

      waitForManagement

      STALWART_URL="${managementUrl}"
      STALWART_USER="${managementUser}"
      STALWART_PASSWORD=$(cat "${administratorSecretFile}")
      STALWART_AUTH=basic
      export STALWART_URL STALWART_USER STALWART_PASSWORD STALWART_AUTH

      stalwart-cli apply --file ${planFile}

      if [ -z "$(ls -A ${applicationsDirectory} 2>/dev/null || true)" ]; then
        stalwart-cli create Action/UpdateApps --json '{}'
      fi

      if [ "$(cat ${appliedPlanMarker} 2>/dev/null || true)" != "${planFile}" ]; then
        restartServer
        stalwart-cli apply --file ${detachPlanFile}
        stalwart-cli apply --file ${planFile}
        echo "${planFile}" > ${appliedPlanMarker}
      fi
    '';
  };
in
{
  imports = [ ../observability-shipper.nix ];

  options.services.stalwartMail = {
    enable = lib.mkEnableOption "the Stalwart mail server";

    package = lib.mkPackageOption pkgs "stalwart_1" { };

    cliPackage = lib.mkPackageOption pkgs "stalwart-cli" { };

    directory = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      default = mailboxes;
      defaultText = lib.literalMD "`mailboxes` with the address helpers from `directory.nix`";
      description = "The mailboxes with helpers such as domainOf and sharedMailboxAddresses, for other modules on the host.";
    };

    mailboxes = lib.mkOption {
      type = lib.types.attrs;
      description = "Domains and mailboxes: primaryDomain, domains, userMailboxes, externalMailboxes and sharedMailboxes.";
    };

    administratorSecretFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding the fallback admin password.";
    };

    cloudflareTokenFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding a Cloudflare token that can edit every mail domain's DNS.";
    };

    relay = {
      region = lib.mkOption {
        type = lib.types.str;
        example = "us-east-2";
      };
      port = lib.mkOption {
        type = lib.types.port;
      };
      implicitTls = lib.mkOption {
        type = lib.types.bool;
        description = "True for port 465, false for STARTTLS on 587.";
      };
      username = lib.mkOption {
        type = lib.types.str;
        description = "Amazon SES SMTP username.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.str;
      };
    };

    blobStore = {
      bucket = lib.mkOption {
        type = lib.types.str;
      };
      region = lib.mkOption {
        type = lib.types.attrs;
        example = { "@type" = "UsEast2"; };
        description = "Stalwart's S3StoreRegion, or a Custom one with a url and region for R2.";
      };
      accessKeyId = lib.mkOption {
        type = lib.types.str;
      };
      secretKeyFile = lib.mkOption {
        type = lib.types.str;
      };
    };
  };

  config = lib.mkIf settings.enable {
    users.users.stalwart = {
      isSystemUser = true;
      group = "stalwart";
      home = stateDirectory;
    };
    users.groups.stalwart = { };

    environment.etc."stalwart/config.json".source = configurationJson;
    environment.etc."stalwart/plan.ndjson".source = planFile;

    environment.systemPackages = [ stalwartPackage stalwartCliPackage ];

    networking.firewall.allowedTCPPorts = [
      smtpPort
      submissionsPort
      imapsPort
      httpsPort
    ];

    systemd.services.stalwart = {
      description = "Stalwart Mail Server";
      documentation = [ "https://stalw.art/docs/" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        ExecStart = "${startServer}/bin/stalwart-server";
        User = "stalwart";
        Group = "stalwart";
        StateDirectory = [ "stalwart" "stalwart/apps" ];
        StateDirectoryMode = "0750";
        Restart = "on-failure";
        RestartSec = 5;
        LimitNOFILE = 65536;
        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged" ];
      };
    };

    systemd.services.stalwart-metrics-password = {
      description = "Create the password Stalwart's Prometheus metrics are scraped with";
      before = [ "stalwart.service" "alloy.service" ];
      requiredBy = [ "stalwart.service" ];
      wantedBy = [ "alloy.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${createMetricsPassword}/bin/stalwart-create-metrics-password";
      };
    };

    services.observabilityShipper.scrapeTargets.stalwart = {
      address = "127.0.0.1:${toString managementPort}";
      metricsPath = metricsPath;
      basicAuth = {
        username = metricsUsername;
        passwordFile = metricsPasswordFile;
      };
    };

    systemd.services.stalwart-apply = {
      description = "Apply the declarative Stalwart configuration";
      after = [ "stalwart.service" ];
      wants = [ "stalwart.service" ];
      wantedBy = [ "multi-user.target" ];

      environment.XDG_CACHE_HOME = cacheDirectory;

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${applyConfiguration}/bin/stalwart-apply-configuration";
        CacheDirectory = "stalwart-apply";
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ stateDirectory ];
      };
    };
  };
}
