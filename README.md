# NixOS Modules

NixOS modules shared across my infrastructure repositories. Each one is
generic: no secrets, hostnames, or client-specific configuration live here.

Consume a tagged release:

```nix
inputs.nixos-modules.url = "github:aydinaksel/nixos-modules/v0.8.0";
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

## Checks

`nix flake check` renders the Alloy configuration with and without extra scrape
targets, and runs `alloy validate` on both. It also checks the compiler cache
module exposes its directory to builds, and builds the patched sccache, which
fails as soon as a nixpkgs update stops the patch applying.
