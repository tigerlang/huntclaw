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
        let
          version = "1.2.1";
          sources = {
            x86_64-linux = {
              file = "huntclaw-linux-x86_64.tar.gz";
              hash = "sha256-ADwqAf32UaLLWf5ZLdIBviTN0r3MbnelBCKb83pEPFw=";
            };
            aarch64-linux = {
              file = "huntclaw-linux-aarch64.tar.gz";
              hash = "sha256-WdsnKlHrjpDzJ/ljjNcJKHBEMX3IMYN+bISf5ccVyj4=";
            };
            x86_64-darwin = {
              file = "huntclaw-macos-x86_64.tar.gz";
              hash = "sha256-FKnp5ZpxtvSSx969275PD49C8j5orWp20Hjcyl4XjiA=";
            };
            aarch64-darwin = {
              file = "huntclaw-macos-aarch64.tar.gz";
              hash = "sha256-pE0xGEb8X8cmvsm5LDMAP597MtWVYXIrSqlwFY3hWRw=";
            };
          };
          source = sources.${pkgs.stdenv.hostPlatform.system};
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "huntclaw";
          inherit version;

          src = pkgs.fetchurl {
            url = "https://github.com/tigerlang/huntclaw/releases/download/v${version}/${source.file}";
            inherit (source) hash;
          };

          sourceRoot = ".";

          installPhase = ''
            runHook preInstall
            mkdir -p "$out/bin"
            cp huntclaw "$out/bin/huntclaw"
            chmod 755 "$out/bin/huntclaw"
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
