{
  lib,
  pkgs,
  settings,
  runtimeDirectory,
  region,
  country,
  sound,
  holdMusic,
}:

let
  extensionRingSeconds = 25;
  devicesPerExtension = 3;
  qualifyFrequencySeconds = 30;
  recordingInProgress = "${settings.recordingDirectory}/in-progress";
  recordingFinished = "${settings.recordingDirectory}/finished";

  codecs = ''
    disallow=all
    allow=opus,g722,ulaw,alaw
  '';

  companyNames = lib.attrNames settings.companies;
  anyCompanyRecords = lib.any (company: company.recording.enable) (lib.attrValues settings.companies);

  tokenVariable = companyName: "TELNYX_TOKEN_${lib.toUpper companyName}";
  dndDevice = companyName: "Custom:dnd-${companyName}";

  telnyxDial =
    companyName: destination:
    "Dial(PJSIP/${destination}@telnyx,,b(telnyx-token^s^1(\${${tokenVariable companyName}})))";

  extensionsOf =
    companyName:
    lib.mapAttrsToList (
      number: extension: extension // { inherit number companyName; }
    ) settings.companies.${companyName}.extensions;

  allExtensions = lib.concatMap extensionsOf companyNames;

  extensionEndpoint = extension: ''
    [${extension.number}]
    type=aor
    max_contacts=${toString devicesPerExtension}
    remove_existing=yes
    qualify_frequency=${toString qualifyFrequencySeconds}
    mailboxes=${extension.number}@${extension.companyName}

    [${extension.number}]
    type=endpoint
    transport=transport-phones
    context=phones-${extension.companyName}
    aors=${extension.number}
    auth=extension-${extension.number}
    callerid="${extension.fullName}" <${extension.number}>
    ${codecs}
    dtmf_mode=rfc4733
    media_encryption=sdes
    rtp_symmetric=yes
    force_rport=yes
    rewrite_contact=yes
    direct_media=no
    send_pai=yes
    rtp_timeout=30
    rtp_timeout_hold=300
    language=${country.language}

  '';

  telnyxEndpoint = ''
    [telnyx]
    type=endpoint
    transport=transport-telnyx
    context=from-telnyx
    aors=telnyx
    ${codecs}
    dtmf_mode=rfc4733
    media_encryption=sdes
    rtp_symmetric=yes
    direct_media=no
    send_connected_line=no
    language=${country.language}

    [telnyx]
    type=aor
    contact=sip:${region.proxy}:5061\;transport=tls
    qualify_frequency=${toString qualifyFrequencySeconds}

    [telnyx]
    type=identify
    endpoint=telnyx
    ${lib.concatMapStrings (address: "match=${address}/32\n") region.signalingAddresses}
  '';

  extensionDialplan = extension: ''
    exten => ${extension.number},hint,PJSIP/${extension.number}
    exten => ${extension.number},1,Dial(PJSIP/${extension.number},${toString extensionRingSeconds})
     same => n,VoiceMail(${extension.number}@${extension.companyName},u)
     same => n,Hangup()
  '';

  inboundRoute = companyName: number: "exten => ${number},1,Goto(inbound-${companyName},s,1)\n";

  callerIdPattern = prefix: if prefix == "+" then "_+X." else "_${prefix}X.";

  outboundRoute = companyName: callerId: ''
    exten => ${callerIdPattern callerId.destinationPrefix},1,Set(CALLERID(num)=${callerId.number})
     same => n,Set(JITTERBUFFER(adaptive)=default)
    ${lib.optionalString settings.companies.${companyName}.recording.enable
      " same => n,Gosub(record-call,s,1(outbound,\${EXTEN},t,r))"
    }
     same => n,${telnyxDial companyName "\${EXTEN}"}
     same => n,Hangup()
  '';

  emergencyRoute = companyName: number: ''
    exten => ${number},1,Set(CALLERID(num)=${settings.companies.${companyName}.emergencyCallerId})
     same => n,${telnyxDial companyName number}
     same => n,Hangup()
  '';

  ringTargets = company: lib.concatMapStringsSep "&" (number: "PJSIP/${number}") company.inbound.ring;

  inboundFlow =
    companyName:
    let
      company = settings.companies.${companyName};
      inbound = company.inbound;
      dialOptions = lib.optionalString inbound.holdMusic "m";
      step = text: " same => n,${text}\n";
    in
    ''
      exten => s,1,Answer()
       same => n,Set(JITTERBUFFER(adaptive)=default)
       same => n,Wait(1)
    ''
    + lib.optionalString inbound.doNotDisturb (
      step "GotoIf($[\"\${DEVICE_STATE(${dndDevice companyName})}\" = \"INUSE\"]?unanswered,1)"
    )
    + lib.optionalString (inbound.greeting != null) (step "Playback(${sound inbound.greeting})")
    + lib.optionalString (company.recording.announcement != null) (
      step "Playback(${sound company.recording.announcement})"
    )
    + lib.optionalString company.recording.enable (
      step "Gosub(record-call,s,1(inbound,\${CALLERID(num)},r,t))"
    )
    + step "Dial(${ringTargets company},${toString inbound.ringSeconds},${dialOptions})"
    + step "Goto(unanswered,1)"
    + ''

      exten => unanswered,1,VoiceMail(${inbound.voicemailExtension}@${companyName},su)
       same => n,Hangup()
    '';

  doNotDisturbToggle = companyName: ''
    exten => *76,hint,${dndDevice companyName}
    exten => *76,1,Set(DEVICE_STATE(${dndDevice companyName})=''${IF($["''${DEVICE_STATE(${dndDevice companyName})}" = "INUSE"]?NOT_INUSE:INUSE)})
     same => n,Playback(''${IF($["''${DEVICE_STATE(${dndDevice companyName})}" = "INUSE"]?do-not-disturb&activated:do-not-disturb&de-activated)})
     same => n,Hangup()
  '';

  companyDialplan =
    companyName:
    let
      company = settings.companies.${companyName};
      nationalDialing = lib.replaceStrings [ "@company@" ] [ companyName ] country.nationalDialing;
    in
    ''
      [extensions-${companyName}]
      ${lib.concatMapStrings extensionDialplan (extensionsOf companyName)}
      [phones-${companyName}]
      include => extensions-${companyName}
      ${lib.concatMapStrings (other: "include => extensions-${other}\n") company.reachableCompanies}
      ${lib.concatMapStrings (
        number: "exten => ${number},1,Goto(outbound-${companyName},${number},1)\n"
      ) country.emergencyNumbers}
      ${nationalDialing}
      exten => _+X.,1,Goto(outbound-${companyName},''${EXTEN},1)
      exten => *98,1,VoiceMailMain(''${CHANNEL(endpoint)}@${companyName},s)
       same => n,Hangup()
      ${lib.optionalString company.inbound.doNotDisturb (doNotDisturbToggle companyName)}
      ${company.extraPhoneDialplan}

      [outbound-${companyName}]
      ${lib.concatMapStrings (emergencyRoute companyName) country.emergencyNumbers}
      ${lib.concatMapStrings (outboundRoute companyName) company.callerIds}

      [inbound-${companyName}]
      ${inboundFlow companyName}
    '';

  recordCall = ''
    [record-call]
    exten => s,1,Set(LOCAL(name)=''${STRFTIME(''${EPOCH},UTC,%Y%m%dT%H%M%SZ)}-''${ARG1}-''${FILTER(+0-9,''${ARG2})}-''${UNIQUEID})
     same => n,Set(LOCAL(path)=${recordingInProgress}/''${name})
     same => n,MixMonitor(''${path}.wav16,b''${ARG3}(''${path}-them.wav16)''${ARG4}(''${path}-me.wav16),${pkgs.coreutils}/bin/mv -f ''${path}.wav16 ''${path}-them.wav16 ''${path}-me.wav16 ${recordingFinished}/)
     same => n,Return()

  '';

  companyVoicemail = companyName: ''
    [${companyName}]
    ${lib.concatMapStrings (
      extension: "${extension.number} => ,${extension.fullName},${extension.email},,delete=no\n"
    ) (extensionsOf companyName)}
  '';
in
{
  "pjsip.conf" = ''
    #include ${runtimeDirectory}/pjsip-transports.conf

    ${telnyxEndpoint}
    ${lib.concatMapStrings extensionEndpoint allExtensions}
    #include ${runtimeDirectory}/pjsip-secrets.conf
  '';

  "extensions.conf" = ''
    [general]

    [globals]
    #include ${runtimeDirectory}/telnyx-tokens.conf

    [telnyx-token]
    exten => s,1,Set(PJSIP_HEADER(add,X-Telnyx-Token)=''${ARG1})
     same => n,Return()

    [from-telnyx]
    ${lib.concatMapStrings (
      companyName:
      lib.concatMapStrings (inboundRoute companyName) settings.companies.${companyName}.numbers
    ) companyNames}
    exten => _X.,1,Hangup()
    exten => _+X.,1,Hangup()

    ${lib.optionalString anyCompanyRecords recordCall}
    ${lib.concatMapStrings companyDialplan companyNames}
  '';

  "voicemail.conf" = ''
    [general]
    format=wav49|wav
    maxmsg=100
    maxsecs=300
    maxsilence=5
    attach=yes
    serveremail=${settings.voicemailEmail.fromAddress}
    mailcmd=${pkgs.msmtp}/bin/msmtp -C ${runtimeDirectory}/msmtprc -a default -t

    ${lib.concatMapStrings companyVoicemail companyNames}
  '';

  "musiconhold.conf" = ''
    ${lib.optionalString (holdMusic != null) ''
      [default]
      mode=files
      directory=${holdMusic}
    ''}
  '';

  "rtp.conf" = ''
    [general]
    rtpstart=${toString settings.rtpPorts.from}
    rtpend=${toString settings.rtpPorts.to}
  '';

  "stasis.conf" = ''
    [threadpool]
  '';

  "indications.conf" = ''
    [general]
    country=${settings.country}

    ${country.tones}
  '';

  "manager.conf" = ''
    [general]
    enabled=no
  '';

  "ccss.conf" = ''
    [general]
    cc_max_requests=0
  '';

  "pjproject.conf" = ''
    [startup]
    type=startup
    log_level=2

    [log_mappings]
    type=log_mappings
    asterisk_error=0,1
    asterisk_warning=2
    asterisk_debug=3,4,5,6
  '';

  "logger.conf" = ''
    [general]

    [logfiles]
    console => notice,warning,error
    messages => notice,warning,error
  '';

  "modules.conf" = ''
    [modules]
    autoload=no

    load=pbx_config.so

    load=res_pjproject.so
    load=res_pjsip.so
    load=res_pjsip_acl.so
    load=res_pjsip_authenticator_digest.so
    load=res_pjsip_outbound_authenticator_digest.so
    load=res_pjsip_caller_id.so
    load=res_pjsip_diversion.so
    load=res_pjsip_dtmf_info.so
    load=res_pjsip_endpoint_identifier_ip.so
    load=res_pjsip_endpoint_identifier_user.so
    load=res_pjsip_exten_state.so
    load=res_pjsip_header_funcs.so
    load=res_pjsip_logger.so
    load=res_pjsip_mwi.so
    load=res_pjsip_mwi_body_generator.so
    load=res_pjsip_nat.so
    load=res_pjsip_outbound_publish.so
    load=res_pjsip_path.so
    load=res_pjsip_pubsub.so
    load=res_pjsip_refer.so
    load=res_pjsip_registrar.so
    load=res_pjsip_rfc3326.so
    load=res_pjsip_sdp_rtp.so
    load=res_pjsip_session.so
    load=res_pjsip_sips_contact.so
    load=chan_pjsip.so

    load=res_rtp_asterisk.so
    load=res_srtp.so
    load=res_crypto.so

    load=codec_opus_open_source.so
    load=codec_g722.so
    load=codec_gsm.so
    load=codec_ulaw.so
    load=codec_alaw.so
    load=codec_resample.so

    load=format_gsm.so
    load=format_sln.so
    load=format_wav.so
    load=format_wav_gsm.so
    load=format_pcm.so
    load=format_ogg_opus_open_source.so

    load=app_dial.so
    load=app_playback.so
    load=app_voicemail.so
    load=app_stack.so
    load=app_mixmonitor.so
    load=app_transfer.so
    load=app_playtones.so

    load=func_callerid.so
    load=func_channel.so
    load=func_strings.so
    load=func_logic.so
    load=func_devstate.so
    load=func_jitterbuffer.so

    load=bridge_builtin_features.so
    load=bridge_builtin_interval_features.so
    load=bridge_holding.so
    load=bridge_native_rtp.so
    load=bridge_simple.so
    load=bridge_softmix.so

    load=res_musiconhold.so

    load=res_sorcery_astdb.so
    load=res_sorcery_config.so
    load=res_sorcery_memory.so
    load=res_sorcery_memory_cache.so

    load=res_timing_timerfd.so
    load=res_stasis.so
  '';
}
