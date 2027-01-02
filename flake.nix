{
  description = "flare";

  nixConfig = {
    bash-prompt = "\[\\e[1m\\e[32mdev-flare\\e[0m:\\w\]\n$ ";
  };

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs?rev=fe977679240ac2027b151ecca1bc6ce808c2e8af";
    flake-utils.url = "github:numtide/flake-utils";
    flare-tests.url = "github:gree/flare-tests";
    flare-tests.inputs.nixpkgs.follows = "nixpkgs";
    flare-tests.inputs.flake-utils.follows = "flake-utils";
    flare-tools.url = "github:gree/flare-tools?rev=a4df2e32743bd803ed2d8ad4ba3925cbaccbdb1f";
    flare-tools.inputs.nixpkgs.follows = "nixpkgs";
    flare-tools.inputs.flake-utils.follows = "flake-utils";
  };

  outputs = { self
            , nixpkgs
            , flake-utils
            , flare-tests
            , flare-tools
            , ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let pkgs = import nixpkgs {inherit system;};
          # the sandbox setup waits for each flared to register with flarei
          # before it sets the node's role (a fixed 1 s wait was not enough)
          flare-tests-exe = flare-tests.packages.${system}.flare-tests.overrideAttrs (o: {
            patches = (o.patches or []) ++ [ ./nix/flare-tests-wait-registered.patch ];
          });
          flare-tools-exe = flare-tools.packages.${system}.flare-tools;
          # Legacy build (default, no RocksDB)
          flare = import ./nix/default.nix {
            inherit pkgs;
            inherit system;
            flare-tests = flare-tests-exe;
            enableRocksdb = false;
          };
          # RocksDB-enabled build
          flare-rocksdb = import ./nix/default.nix {
            inherit pkgs;
            inherit system;
            flare-tests = flare-tests-exe;
            enableRocksdb = true;
          };
          shell = import ./nix/shell.nix {
            inherit pkgs;
            inherit system;
            flare-tools = flare-tools-exe;
            flare-tests = flare-tests-exe;
          };
          test-flare = with pkgs; runCommand "test-flare" {
            buildInputs = [
              flare
              flare-tests-exe
              coreutils
            ];
          } ''
              mkdir -p $out/
              export NIX_REDIRECTS=/etc/protocols=${iana-etc}/etc/protocols
              export LD_PRELOAD=${libredirect}/lib/libredirect.so
              # Bound the run so a hung/looping test fails in minutes instead of
              # burning the 6h GitHub job limit with no output.
              timeout --signal=TERM --kill-after=30 1200 flare-tests
              unset NIX_REDIRECTS LD_PRELOAD
              touch $out/done
          '';
          test-flare-rocksdb = with pkgs; runCommand "test-flare-rocksdb" {
            buildInputs = [
              flare-rocksdb
              flare-tests-exe
              coreutils
            ];
          } ''
              mkdir -p $out/
              export NIX_REDIRECTS=/etc/protocols=${iana-etc}/etc/protocols
              export LD_PRELOAD=${libredirect}/lib/libredirect.so
              # Bound the run so a hung/looping test fails in minutes instead of
              # burning the 6h GitHub job limit with no output.
              timeout --signal=TERM --kill-after=30 1200 flare-tests
              unset NIX_REDIRECTS LD_PRELOAD
              touch $out/done
          '';
      in {
        # Exported packages.
        defaultPackage = flare;
        packages = {
          inherit flare;
          inherit flare-rocksdb;
          inherit test-flare;
          inherit test-flare-rocksdb;
        };
        devShell = shell;
      }
    );
}
