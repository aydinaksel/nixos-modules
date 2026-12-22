# NixOS Modules

NixOS modules shared across my infrastructure repositories. Each one is
generic: no secrets, hostnames, or client-specific configuration live here.

Consume a tagged release:

```nix
inputs.nixos-modules.url = "github:aydinaksel/nixos-modules/v0.10.1";
```

## Observability Shipper

`nixosModules.observability-shipper` runs Grafana Alloy to ship the systemd
journal to Loki and machine metrics to Mimir on argus. When host-proxy is
enabled, its metrics are scraped and shipped too, as are any local endpoints
listed in `scrapeTargets`. A target is a plain `host:port` scraped at
`/metrics`, or an attribute set with its own `metricsPath` and `basicAuth`, for
an endpoint such as Stalwart's that serves metrics elsewhere and must not be
open to everyone. The password file is handed to Alloy as a systemd credential.

The host's token is its whole identity. Argus maps each token to a tenant such
as `fbrmarble.pan`, so a host can only ever write as itself, and its token
cannot read anything back. The host attaches no labels of its own beyond
`job` and the journal's `unit`.

Lines written by Rust's `tracing` formatter get their level as structured
metadata, and their leading timestamp dropped, since the journal already has
one. Other lines pass through unchanged.

```nix
{ config, nixos-modules, ... }:

{
  imports = [ nixos-modules.nixosModules.observability-shipper ];

  sops.secrets."argus-logs-metrics-ingest-token".restartUnits = [ "alloy.service" ];

  services.observabilityShipper = {
    enable = true;
    tokenFile = config.sops.secrets."argus-logs-metrics-ingest-token".path;
  };
}
```

Argus accepts a host once the SHA-256 digest of its token is listed against
its tenant. Compute the digest with `printf %s "$token" | sha256sum`.

## Shared Compiler Cache

Crane builds on a host share compiled crates through sccache at
`/var/cache/sccache`. It has two halves that must agree on that path, so both
live here.

`nixosModules.shared-compiler-cache` is the machine half. It creates the
directory, writable by every Nix build user through the `nixbld` group, and
exposes it inside the build sandbox:

```nix
{ nixos-modules, ... }:

{
  imports = [ nixos-modules.nixosModules.shared-compiler-cache ];

  services.sharedCompilerCache.enable = true;
}
```

`lib.sharedCompilerCache pkgs` is the build half, for crane's `commonArgs`. Its
`package` is sccache patched to write cache entries readable by the other build
users and to tolerate failing to touch an entry it does not own:

```nix
let
  compilerCache = nixos-modules.lib.sharedCompilerCache pkgs;
in
{
  commonArgs = {
    inherit (compilerCache) preBuild postBuild;
    nativeBuildInputs = [ compilerCache.package ];
  };
}
```

A build only uses the cache when the directory is writable, so the same flake
builds anywhere. On a host without the module it compiles from scratch, with
no error.

## Stalwart Mail

`nixosModules.stalwart-mail` runs a [Stalwart](https://stalw.art) v1 mail
server from a declarative list of domains and mailboxes. It manages each
domain's certificates and mail DNS records through Cloudflare, sends outbound
mail through an Amazon SES relay, and keeps message bodies in S3. Stalwart's
metrics are scraped by the observability shipper, which the module imports.

```nix
{ config, nixos-modules, ... }:

{
  imports = [ nixos-modules.nixosModules.stalwart-mail ];

  services.stalwartMail = {
    enable = true;
    mailboxes = import ./mailboxes.nix;
    administratorSecretFile = config.sops.secrets."stalwart-fallback-admin-secret".path;
    cloudflareTokenFile = config.sops.secrets."cloudflare-example-dns-api-token".path;

    relay = {
      region = "us-east-2";
      port = 465;
      implicitTls = true;
      username = "AKIA...";
      passwordFile = config.sops.secrets."amazon-ses-example-smtp-password".path;
    };

    blobStore = {
      bucket = "example-mail-blobs";
      region."@type" = "UsEast2";
      accessKeyId = "AKIA...";
      secretKeyFile = config.sops.secrets."amazon-s3-example-mail-blobs-secret-key".path;
    };
  };
}
```

`mailboxes` holds `primaryDomain`, `domains`, `userMailboxes`,
`externalMailboxes` and `sharedMailboxes`. The same list, with helpers such as
`domainOf` and `sharedMailboxAddresses`, is readable by other modules on the
host as `config.services.stalwartMail.directory`.

`package` and `cliPackage` default to nixpkgs' `stalwart_1` and `stalwart-cli`.
A host on a stable channel without them sets both from nixpkgs-unstable.

## Phone System

`nixosModules.phone-system` runs Asterisk on Telnyx for one or more companies on
one server. Phones register over TLS with SRTP on `phonePort`, which is open to
everyone. Telnyx reaches the server on `telnyxPort`, which the firewall opens
only to Telnyx's signaling addresses for `telnyxRegion`.

Each company has its own Telnyx IP connection. Telnyx accepts a call only when
it comes from the server's address and carries the connection's
`X-Telnyx-Token`, so a leaked token is useless anywhere else. Asterisk adds each
company's token to its outgoing calls, reading it at start from
`telnyxTokenFile` into memory, never into the Nix store.

```nix
{ config, nixos-modules, ... }:

let
  secretPath = name: config.sops.secrets.${name}.path;
in
{
  imports = [ nixos-modules.nixosModules.phone-system ];

  services.phoneSystem = {
    enable = true;
    domain = "sip.example.com";
    cloudflareTokenFile = secretPath "cloudflare-example-dns-api-token";
    phonePort = 5161;
    telnyxPort = 5162;
    rtpPorts = {
      from = 10000;
      to = 20000;
    };
    telnyxRegion = "us";
    country = "us";

    voicemailEmail = {
      fromAddress = "voicemail@example.com";
      smtpHost = "email-smtp.us-east-2.amazonaws.com";
      smtpPort = 465;
      username = "AKIA...";
      passwordFile = secretPath "amazon-ses-smtp-password";
    };

    companies.example = {
      numbers = [ "+13465550100" ];
      callerIds = [
        {
          destinationPrefix = "+";
          number = "+13465550100";
        }
      ];
      emergencyCallerId = "+13465550100";
      telnyxTokenFile = secretPath "telnyx-token-example";
      extensions."101" = {
        fullName = "Someone";
        email = "someone@example.com";
      };
      inbound = {
        ring = [ "101" ];
        voicemailExtension = "101";
      };
    };
  };
}
```

A company's incoming calls answer, then optionally play a `greeting`, ring every
extension in `ring` with hold music, and go to `voicemailExtension`'s mailbox.
`doNotDisturb` lets `*76` send them straight to voicemail. `recording` records
each call into `recordingDirectory`, after an optional consent
`announcement`. Anything the options do not cover goes in `extraPhoneDialplan`.
`reachableCompanies` lets one company's phones dial another's extensions.

`country` sets dial tones, prompt language, emergency numbers and national
dialing: `us` dials 911, 933, ten-digit and `011` numbers; `uk` dials 999, 112,
`0` and `00` numbers. Every phone can also dial `+` numbers, and `*98` for
voicemail.

Extension passwords are generated once into `passwordDirectory`, readable by
`passwordGroup` so a phone setup service can hand them out. Deploys reload
Asterisk rather than restart it, so calls in progress are not dropped.

In Telnyx, each company needs an IP connection with the server's address,
`telnyxPort` and TLS inbound, `+E.164` called numbers, SRTP, its token, and an
outbound voice profile.

## Checks

`nix flake check` renders the Alloy configuration with and without extra scrape
targets, and runs `alloy validate` on both. It also checks the compiler cache
module exposes its directory to builds, and builds the patched sccache, which
fails as soon as a nixpkgs update stops the patch applying.

For the phone system it renders two examples, two companies in the United
States and one company in the United Kingdom with every call flow option, then
starts Asterisk with each in the build sandbox. The check fails if a context,
endpoint or token does not load, or if Asterisk logs any error.
A NixOS test then boots a virtual machine with the module and lets systemd
start and reload Asterisk, as on a server, and checks its runtime files belong
to the asterisk user, everything loads, and both ports listen.
