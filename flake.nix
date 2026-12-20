{
  description = "huntclaw - fast find-and-replace";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];

      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));

      mkHuntclaw = pkgs:
        pkgs.stdenvNoCC.mkDerivation {
          pname = "huntclaw";
          version = "1.2.2";

          src = pkgs.lib.cleanSource ./.;
          nativeBuildInputs = [ pkgs.zig ];

          dontConfigure = true;

          buildPhase = ''
            runHook preBuild
            export HOME="$TMPDIR"
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
            zig build --release=fast
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            install -Dm755 zig-out/bin/huntclaw "$out/bin/huntclaw"
            runHook postInstall
          '';

          meta = {
            description = "Fast find-and-replace utility";
            homepage = "https://github.com/tigerlang/huntclaw";
            license = pkgs.lib.licenses.asl20;
            maintainers = [ ];
            platforms = systems;
            mainProgram = "huntclaw";
          };
        };
    in
    {
      packages = forAllSystems (pkgs:
        let
          huntclaw = mkHuntclaw pkgs;
        in
        {
          inherit huntclaw;
          default = huntclaw;
        });

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = "${mkHuntclaw pkgs}/bin/huntclaw";
        };
      });

      checks = forAllSystems (pkgs: {
        huntclaw = mkHuntclaw pkgs;
      });
    };
}
