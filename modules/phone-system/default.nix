{
  config,
  lib,
  pkgs,
  ...
}:

let
  settings = config.services.phoneSystem;

  runtimeDirectory = "/run/asterisk";
  certificateDirectory = "/var/lib/acme/${settings.domain}";
  extensionPasswordBytes = 16;
  telnyxTokenPattern = "[A-Za-z0-9-]{12,48}";
  extensionNumberPattern = "[1-8][0-9]{2}";
  internationalNumberPattern = "\\+[1-9][0-9]{6,14}";

  region = (import ./telnyx-regions.nix).${settings.telnyxRegion};
  country = (import ./countries.nix).${settings.country};

  companyNames = lib.attrNames settings.companies;
  extensionNumbersOf = companyName: lib.attrNames settings.companies.${companyName}.extensions;
  allExtensionNumbers = lib.concatMap extensionNumbersOf companyNames;
  allNumbers = lib.concatMap (company: company.numbers) (lib.attrValues settings.companies);
  anyCompanyRecords = lib.any (company: company.recording.enable) (lib.attrValues settings.companies);
  tokenVariable = companyName: "TELNYX_TOKEN_${lib.toUpper companyName}";

  sound =
    file:
    "${
      pkgs.runCommand "phone-sound" { nativeBuildInputs = [ pkgs.sox ]; } ''
        mkdir -p "$out"
        sox ${file} -r 16000 -c 1 -t raw -e signed-integer -b 16 "$out/sound.sln16"
        sox ${file} -r 8000 -c 1 -b 16 "$out/sound.wav"
      ''
    }/sound";

  holdMusic =
    if settings.holdMusicDirectory == null then
      null
    else
      pkgs.runCommand "phone-hold-music" { nativeBuildInputs = [ pkgs.sox ]; } ''
        shopt -s nullglob
        mkdir -p "$out"
        for master in ${settings.holdMusicDirectory}/*.wav; do
          name=$(basename "$master" .wav)
          sox "$master" -r 16000 -c 1 -t raw -e signed-integer -b 16 "$out/$name.sln16"
          sox "$master" -r 8000 -c 1 -b 16 "$out/$name.wav"
        done
      '';

  configurationFiles = import ./configuration-files.nix {
    inherit
      lib
      pkgs
      settings
      runtimeDirectory
      region
      country
      sound
      holdMusic
      ;
  };

  companyAssertions =
    companyName:
    let
      company = settings.companies.${companyName};
      ownExtensions = extensionNumbersOf companyName;
      unknownRingExtensions = lib.subtractLists ownExtensions company.inbound.ring;
      unknownCompanies = lib.subtractLists companyNames company.reachableCompanies;
      prefixes = map (callerId: callerId.destinationPrefix) company.callerIds;
    in
    [
      {
        assertion = unknownRingExtensions == [ ];
        message = "phoneSystem.companies.${companyName}.inbound.ring names extensions it does not have: ${toString unknownRingExtensions}";
      }
      {
        assertion = lib.elem company.inbound.voicemailExtension ownExtensions;
        message = "phoneSystem.companies.${companyName}.inbound.voicemailExtension ${company.inbound.voicemailExtension} is not one of its extensions.";
      }
      {
        assertion = unknownCompanies == [ ];
        message = "phoneSystem.companies.${companyName}.reachableCompanies names companies that do not exist: ${toString unknownCompanies}";
      }
      {
        assertion = lib.elem "+" prefixes;
        message = "phoneSystem.companies.${companyName}.callerIds needs an entry with destinationPrefix \"+\" for every other destination.";
      }
      {
        assertion = lib.allUnique prefixes;
        message = "phoneSystem.companies.${companyName}.callerIds lists a destinationPrefix twice: ${toString prefixes}";
      }
      {
        assertion = !company.inbound.holdMusic || settings.holdMusicDirectory != null;
        message = "phoneSystem.companies.${companyName}.inbound.holdMusic needs phoneSystem.holdMusicDirectory.";
      }
    ];

  internationalNumber = lib.types.strMatching internationalNumberPattern;

  extensionOptions = {
    options = {
      fullName = lib.mkOption {
        type = lib.types.strMatching "[^\"<>,]+";
        description = "Name shown to colleagues when this extension calls them.";
      };
      email = lib.mkOption {
        type = lib.types.strMatching "[^@[:space:],]+@[^@[:space:],]+";
        description = "Address that receives this extension's voicemail.";
      };
    };
  };

  callerIdOptions = {
    options = {
      destinationPrefix = lib.mkOption {
        type = lib.types.strMatching "\\+[0-9]*";
        example = "+1";
        description = "Calls to numbers starting with this show `number`. The longest matching prefix wins, and `+` matches every number.";
      };
      number = lib.mkOption {
        type = internationalNumber;
        description = "One of the company's numbers, in E.164.";
      };
    };
  };

  companyOptions = {
    options = {
      numbers = lib.mkOption {
        type = lib.types.nonEmptyListOf internationalNumber;
        description = "The company's Telnyx numbers in E.164. Calls to them follow `inbound`.";
      };
      callerIds = lib.mkOption {
        type = lib.types.nonEmptyListOf (lib.types.submodule callerIdOptions);
        description = "Which number outgoing calls show, by destination.";
      };
      emergencyCallerId = lib.mkOption {
        type = internationalNumber;
        description = "Number emergency calls show. Its Telnyx emergency address is where responders go.";
      };
      telnyxTokenFile = lib.mkOption {
        type = lib.types.str;
        description = "File holding the X-Telnyx-Token of the company's Telnyx IP connection.";
      };
      extensions = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule extensionOptions);
        description = "People, keyed by three-digit extension number unique on this server.";
      };
      reachableCompanies = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Other companies on this server whose extensions this company's phones can dial.";
      };
      inbound = {
        ring = lib.mkOption {
          type = lib.types.nonEmptyListOf (lib.types.strMatching extensionNumberPattern);
          description = "Extensions that ring together on an incoming call.";
        };
        ringSeconds = lib.mkOption {
          type = lib.types.ints.positive;
          default = 30;
        };
        greeting = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default = null;
          description = "WAV played to callers before the phones ring.";
        };
        holdMusic = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Play holdMusicDirectory to callers while the phones ring.";
        };
        voicemailExtension = lib.mkOption {
          type = lib.types.strMatching extensionNumberPattern;
          description = "Mailbox for incoming calls nobody answers.";
        };
        doNotDisturb = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Let *76 send every incoming call straight to voicemail, until it is dialled again.";
        };
      };
      recording = {
        enable = lib.mkEnableOption "recording every call to and from the company's numbers into recordingDirectory";
        announcement = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default = null;
          description = "WAV played to incoming callers before recording, such as a consent notice.";
        };
      };
      extraPhoneDialplan = lib.mkOption {
        type = lib.types.lines;
        default = "";
        description = "Asterisk dialplan lines added to what the company's phones can dial, for flows the options do not cover.";
      };
    };
  };

  extensionPasswords = pkgs.writeShellApplication {
    name = "phone-extension-passwords";
    runtimeInputs = [
      pkgs.openssl
      pkgs.coreutils
      pkgs.findutils
    ];
    text = ''
      configured_extensions=" ${toString allExtensionNumbers} "
      install -d -m 0750 -o root -g ${settings.passwordGroup} ${settings.passwordDirectory}

      for extension in $configured_extensions; do
        password_file="${settings.passwordDirectory}/ext-password-$extension"
        legacy_password_file="/var/lib/asterisk/ext-password-$extension"
        if [ ! -f "$password_file" ] && [ -f "$legacy_password_file" ]; then
          mv "$legacy_password_file" "$password_file"
        fi
        if [ ! -f "$password_file" ]; then
          openssl rand -hex ${toString extensionPasswordBytes} > "$password_file"
        fi
        chown root:${settings.passwordGroup} "$password_file"
        chmod 0440 "$password_file"
      done

      while IFS= read -r password_file; do
        extension="''${password_file##*/ext-password-}"
        if [[ "$configured_extensions" != *" $extension "* ]]; then
          rm -f "$password_file"
        fi
      done < <(find ${settings.passwordDirectory} -maxdepth 1 -name 'ext-password-*')
    '';
  };

  telnyxToken = companyName: ''
    token=$(cat ${settings.companies.${companyName}.telnyxTokenFile})
    if [[ ! "$token" =~ ^${telnyxTokenPattern}$ ]]; then
      echo "The Telnyx token for ${companyName} is not 12 to 48 letters, digits and hyphens." >&2
      exit 1
    fi
    echo "${tokenVariable companyName}=$token" >> ${runtimeDirectory}/telnyx-tokens.conf
  '';

  writeSecrets = pkgs.writeShellApplication {
    name = "phone-system-secrets";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.gawk
      pkgs.coreutils
    ];
    text = ''
      umask 077

      : > ${runtimeDirectory}/pjsip-secrets.conf
      extensions=(${toString allExtensionNumbers})
      for extension in "''${extensions[@]}"; do
        password=$(cat "${settings.passwordDirectory}/ext-password-$extension")
        printf '\n[extension-%s]\ntype=auth\nauth_type=userpass\nusername=%s\npassword=%s\n' \
          "$extension" "$extension" "$password" >> ${runtimeDirectory}/pjsip-secrets.conf
      done

      : > ${runtimeDirectory}/telnyx-tokens.conf
      ${lib.concatMapStrings telnyxToken companyNames}

      public_address=$(ip -4 route get 1.1.1.1 | awk '{ for (field = 1; field <= NF; field++) if ($field == "src") print $(field + 1) }')
      : > ${runtimeDirectory}/pjsip-transports.conf
      for transport in phones:${toString settings.phonePort} telnyx:${toString settings.telnyxPort}; do
        printf '[transport-%s]\ntype=transport\nprotocol=tls\nbind=%s:%s\ncert_file=%s\npriv_key_file=%s\nca_list_file=/etc/ssl/certs/ca-certificates.crt\nmethod=tlsv1_2\n\n' \
          "''${transport%%:*}" "$public_address" "''${transport##*:}" \
          ${certificateDirectory}/fullchain.pem ${certificateDirectory}/key.pem >> ${runtimeDirectory}/pjsip-transports.conf
      done

      {
        printf 'defaults\nauth on\ntls on\ntls_starttls off\ntls_trust_file /etc/ssl/certs/ca-certificates.crt\n\n'
        printf 'account default\nhost %s\nport %s\nfrom %s\nuser %s\npassword %s\n' \
          ${settings.voicemailEmail.smtpHost} ${toString settings.voicemailEmail.smtpPort} \
          ${settings.voicemailEmail.fromAddress} \
          ${settings.voicemailEmail.username} "$(cat ${settings.voicemailEmail.passwordFile})"
      } > ${runtimeDirectory}/msmtprc

      chown asterisk:asterisk ${runtimeDirectory}/pjsip-secrets.conf ${runtimeDirectory}/telnyx-tokens.conf \
        ${runtimeDirectory}/pjsip-transports.conf ${runtimeDirectory}/msmtprc
      chmod 0400 ${runtimeDirectory}/pjsip-secrets.conf ${runtimeDirectory}/telnyx-tokens.conf \
        ${runtimeDirectory}/pjsip-transports.conf ${runtimeDirectory}/msmtprc
    '';
  };

  asteriskCommand = "${config.services.asterisk.package}/bin/asterisk -C /etc/asterisk/asterisk.conf";

  telnyxOnlyIptablesRules = lib.concatMapStrings (address: ''
    iptables -A nixos-fw -p tcp --dport ${toString settings.telnyxPort} -s ${address} -j nixos-fw-accept
  '') region.signalingAddresses;
in
{
  options.services.phoneSystem = {
    enable = lib.mkEnableOption "an Asterisk phone system on Telnyx, for one or more companies";

    domain = lib.mkOption {
      type = lib.types.str;
      example = "sip.kemset.com";
      description = "Name phones connect to. Its certificate comes from Let's Encrypt over Cloudflare DNS.";
    };

    cloudflareTokenFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding a Cloudflare token that can edit the domain's DNS.";
    };

    phonePort = lib.mkOption {
      type = lib.types.port;
      description = "TLS port phones register on, open to everyone.";
    };

    telnyxPort = lib.mkOption {
      type = lib.types.port;
      description = "TLS port Telnyx sends calls to, open only to Telnyx's signaling addresses for the region.";
    };

    rtpPorts = {
      from = lib.mkOption { type = lib.types.port; };
      to = lib.mkOption { type = lib.types.port; };
    };

    telnyxRegion = lib.mkOption {
      type = lib.types.enum (lib.attrNames (import ./telnyx-regions.nix));
      description = "Telnyx SIP region the server sends calls to and accepts them from.";
    };

    country = lib.mkOption {
      type = lib.types.enum (lib.attrNames (import ./countries.nix));
      description = "Sets dial tones, prompt language, emergency numbers and how national numbers are dialled.";
    };

    holdMusicDirectory = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Directory of WAV files played to callers waiting for an answer.";
    };

    recordingDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/spool/asterisk/monitor";
      description = "Recordings are written to `in-progress` and moved to `finished` when the call ends.";
    };

    passwordDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/asterisk-extension-passwords";
      description = "Directory holding one generated ext-password-<extension> file per extension.";
    };

    passwordGroup = lib.mkOption {
      type = lib.types.str;
      default = "extension-passwords";
      description = "Group that may read the extension passwords, for a phone setup service.";
    };

    voicemailEmail = {
      fromAddress = lib.mkOption { type = lib.types.str; };
      smtpHost = lib.mkOption { type = lib.types.str; };
      smtpPort = lib.mkOption {
        type = lib.types.port;
        description = "An implicit TLS port, such as 465.";
      };
      username = lib.mkOption {
        type = lib.types.strMatching "AKIA[0-9A-Z]{16}";
        description = "Access key ID of the server's own SES SMTP user, which aws-mail-resources manages.";
      };
      passwordFile = lib.mkOption { type = lib.types.str; };
    };

    companies = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule companyOptions);
      description = "Companies keyed by a short lowercase name, used in dialplan contexts and voicemail.";
    };
  };

  config = lib.mkIf settings.enable {
    assertions = [
      {
        assertion = lib.all (
          number: builtins.match extensionNumberPattern number != null
        ) allExtensionNumbers;
        message = "phoneSystem extensions must be three digits from 100 to 899, got: ${toString allExtensionNumbers}";
      }
      {
        assertion = lib.allUnique allExtensionNumbers;
        message = "phoneSystem extensions must be unique across companies, got: ${toString allExtensionNumbers}";
      }
      {
        assertion = lib.intersectLists allExtensionNumbers country.emergencyNumbers == [ ];
        message = "phoneSystem extensions must not be emergency numbers: ${toString country.emergencyNumbers}";
      }
      {
        assertion = lib.allUnique allNumbers;
        message = "phoneSystem numbers must each belong to one company, got: ${toString allNumbers}";
      }
      {
        assertion = lib.all (name: builtins.match "[a-z]+" name != null) companyNames;
        message = "phoneSystem company names must be lowercase letters, got: ${toString companyNames}";
      }
      {
        assertion = settings.phonePort != settings.telnyxPort;
        message = "phoneSystem.phonePort and telnyxPort must differ, so Telnyx's port can be firewalled.";
      }
    ]
    ++ lib.concatMap companyAssertions companyNames;

    users.groups.${settings.passwordGroup} = { };

    services.asterisk = {
      enable = true;
      confFiles = configurationFiles;
    };

    security.acme.certs.${settings.domain} = {
      dnsProvider = "cloudflare";
      credentialFiles.CF_DNS_API_TOKEN_FILE = settings.cloudflareTokenFile;
      group = "asterisk";
      reloadServices = [ "asterisk.service" ];
    };

    systemd.services.phone-extension-passwords = {
      description = "Create a SIP password for every phone extension";
      wantedBy = [ "multi-user.target" ];
      before = [ "asterisk.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${extensionPasswords}/bin/phone-extension-passwords";
      };
    };

    systemd.services.asterisk = {
      after = [
        "network-online.target"
        "acme-${settings.domain}.service"
        "phone-extension-passwords.service"
      ];
      wants = [ "network-online.target" ];
      requires = [
        "acme-${settings.domain}.service"
        "phone-extension-passwords.service"
      ];
      preStart = lib.mkForce "";
      reloadTriggers = lib.attrValues configurationFiles ++ [ writeSecrets ];
      serviceConfig = {
        RuntimeDirectory = "asterisk";
        RuntimeDirectoryMode = "0750";
        RuntimeDirectoryPreserve = true;
        ExecStartPre = [ "+${writeSecrets}/bin/phone-system-secrets" ];
        ExecStart = lib.mkForce "${asteriskCommand} -f";
        User = "asterisk";
        Group = "asterisk";
        ExecReload = lib.mkForce [
          "+${writeSecrets}/bin/phone-system-secrets"
          "${asteriskCommand} -rx 'core reload'"
        ];
        Type = lib.mkForce "simple";

        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ReadWritePaths = [
          "/var/lib/asterisk"
          "/var/log/asterisk"
          "/var/spool/asterisk"
        ]
        ++ lib.optional anyCompanyRecords settings.recordingDirectory;
        ProtectHome = true;
        PrivateTmp = true;
        ProtectControlGroups = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        RestrictSUIDSGID = true;
        RestrictNamespaces = true;
        LockPersonality = true;
      };
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/asterisk 0750 asterisk asterisk -"
      "d /var/log/asterisk 0750 asterisk asterisk -"
      "d /var/spool/asterisk 0750 asterisk asterisk -"
      "d /var/spool/asterisk/voicemail 0750 asterisk asterisk -"
      "d /var/lib/asterisk/sounds 0750 asterisk asterisk -"
      "L+ /var/lib/asterisk/sounds/en - - - - ${config.services.asterisk.package}/var/lib/asterisk/sounds/en"
      "L+ /var/lib/asterisk/documentation - - - - ${config.services.asterisk.package}/var/lib/asterisk/documentation"
      "L+ /var/lib/asterisk/keys - - - - ${config.services.asterisk.package}/var/lib/asterisk/keys"
    ]
    ++ lib.optionals anyCompanyRecords [
      "d ${settings.recordingDirectory} 0750 asterisk asterisk -"
      "d ${settings.recordingDirectory}/in-progress 0750 asterisk asterisk -"
      "d ${settings.recordingDirectory}/finished 0750 asterisk asterisk -"
    ];

    networking.firewall = {
      allowedTCPPorts = [ settings.phonePort ];
      allowedUDPPortRanges = [ settings.rtpPorts ];
      extraCommands = lib.mkIf (!config.networking.nftables.enable) telnyxOnlyIptablesRules;
      extraInputRules = lib.mkIf config.networking.nftables.enable ''
        ip saddr { ${lib.concatStringsSep ", " region.signalingAddresses} } tcp dport ${toString settings.telnyxPort} accept
      '';
    };
  };
}
