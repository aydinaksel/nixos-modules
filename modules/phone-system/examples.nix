{ pkgs }:

let
  silence = pkgs.runCommand "silence.wav" { nativeBuildInputs = [ pkgs.sox ]; } ''
    sox -n -r 8000 -c 1 "$out" trim 0.0 0.5
  '';
  holdMusic = pkgs.runCommand "hold-music" { nativeBuildInputs = [ pkgs.sox ]; } ''
    mkdir -p "$out"
    sox -n -r 8000 -c 1 "$out/hold.wav" trim 0.0 0.5
  '';
  voicemailEmail = {
    fromAddress = "voicemail@example.com";
    smtpHost = "email-smtp.us-east-2.amazonaws.com";
    smtpPort = 465;
    usernameFile = "/run/secrets/smtp-username";
    passwordFile = "/run/secrets/smtp-password";
  };
in
{
  twoCompaniesInTheUnitedStates = {
    enable = true;
    domain = "sip.example.com";
    cloudflareTokenFile = "/run/secrets/cloudflare";
    phonePort = 5161;
    telnyxPort = 5162;
    rtpPorts = {
      from = 10000;
      to = 20000;
    };
    telnyxRegion = "us";
    country = "us";
    inherit voicemailEmail;
    companies = {
      kemset = {
        numbers = [ "+13465550100" ];
        callerIds = [
          {
            destinationPrefix = "+";
            number = "+13465550100";
          }
        ];
        emergencyCallerId = "+13465550100";
        telnyxTokenFile = "/run/secrets/telnyx-token-kemset";
        reachableCompanies = [ "thermalith" ];
        extensions = {
          "101" = {
            fullName = "First Person";
            email = "first@example.com";
          };
          "102" = {
            fullName = "Second Person";
            email = "second@example.com";
          };
        };
        inbound = {
          ring = [
            "101"
            "102"
          ];
          voicemailExtension = "101";
        };
      };
      thermalith = {
        numbers = [ "+12135550100" ];
        callerIds = [
          {
            destinationPrefix = "+";
            number = "+12135550100";
          }
        ];
        emergencyCallerId = "+12135550100";
        telnyxTokenFile = "/run/secrets/telnyx-token-thermalith";
        reachableCompanies = [ "kemset" ];
        extensions."201" = {
          fullName = "Third Person";
          email = "third@example.com";
        };
        inbound = {
          ring = [ "201" ];
          voicemailExtension = "201";
        };
      };
    };
  };

  oneCompanyInTheUnitedKingdom = {
    enable = true;
    domain = "sip.example.co.uk";
    cloudflareTokenFile = "/run/secrets/cloudflare";
    phonePort = 5161;
    telnyxPort = 5162;
    rtpPorts = {
      from = 10000;
      to = 20000;
    };
    telnyxRegion = "eu";
    country = "uk";
    holdMusicDirectory = holdMusic;
    inherit voicemailEmail;
    companies.chichek = {
      numbers = [
        "+441904550100"
        "+13235550100"
      ];
      callerIds = [
        {
          destinationPrefix = "+1";
          number = "+13235550100";
        }
        {
          destinationPrefix = "+";
          number = "+441904550100";
        }
      ];
      emergencyCallerId = "+441904550100";
      telnyxTokenFile = "/run/secrets/telnyx-token-chichek";
      extensions."200" = {
        fullName = "Only Person";
        email = "only@example.co.uk";
      };
      inbound = {
        ring = [ "200" ];
        greeting = silence;
        holdMusic = true;
        voicemailExtension = "200";
        doNotDisturb = true;
      };
      recording = {
        enable = true;
        announcement = silence;
      };
    };
  };
}
