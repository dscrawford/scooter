{
  description = "TLA+ models of Scooter's concurrent state";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { nixpkgs, ... }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
    in {
      devShells = forAll (pkgs: {
        default = pkgs.mkShell { packages = [ pkgs.tlaplus pkgs.bash pkgs.coreutils pkgs.gnugrep ]; };
      });
      apps = forAll (pkgs: {
        check = {
          type = "app";
          program = toString (pkgs.writeShellScript "check" ''
            export PATH=${pkgs.lib.makeBinPath [ pkgs.tlaplus pkgs.coreutils pkgs.gnugrep pkgs.bash ]}:$PATH
            exec ./scripts/check.sh "$@"
          '');
        };
      });
    };
}
