{ config, lib, ... }:

let
  cache = config.services.sharedCompilerCache;
  inherit (import ../lib/shared-compiler-cache.nix) directory;
  buildGroup = "nixbld";
in
{
  options.services.sharedCompilerCache.enable = lib.mkEnableOption "a compiler cache at ${directory} shared by every Nix build on this host";

  config = lib.mkIf cache.enable {
    nix.settings.extra-sandbox-paths = [ directory ];

    systemd.tmpfiles.rules = [
      "d ${directory} 2770 root ${buildGroup} -"
      "A+ ${directory} - - - - group:${buildGroup}:rwx,default:group:${buildGroup}:rwx,default:mask::rwx"
    ];
  };
}
