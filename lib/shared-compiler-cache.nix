let
  directory = "/var/cache/sccache";
  maximumSizeGibibytes = 100;
in
{
  inherit directory;

  forCrane = pkgs: {
    package = pkgs.sccache.overrideAttrs (previous: {
      patches = (previous.patches or [ ]) ++ [ ./sccache-shared-cache-reads.patch ];
    });

    preBuild = ''
      if [ -w ${directory} ]; then
        export RUSTC_WRAPPER=sccache
        export SCCACHE_DIR=${directory}
        export SCCACHE_CACHE_SIZE=${toString maximumSizeGibibytes}G
      fi
    '';

    postBuild = ''
      if [ -n "''${RUSTC_WRAPPER:-}" ]; then
        sccache --show-stats
        sccache --stop-server
      fi
    '';
  };
}
