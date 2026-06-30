# flake.nix — jank-xa8-repro
#
# Minimal repro of the jank bzt-xa8 concurrent-JIT race. `nix run .#` runs
# repro.jank under a KNOWN-BAD jank pinned to rev
# c434da7eabb56cef9275f29b908370629cd48055 (in flake.lock) and crashes reliably
# (SIGSEGV/SIGABRT) via two futures concurrently JIT-compiling distinct fns.
#
# jank is built here with the stable, binary-cached llvmPackages_22 (NOT jank's
# own llvmPackages_git, which builds LLVM from source + runs its full test suite
# — unusable for a quick hand-off repro). The exact jank *source* rev is a
# flake input (jank-src, flake=false, with submodules) so it can be overridden.
#
# Test the FIX by overriding jank-src with a patched (non-git) tree — see README
# §"Test the fix":
#   nix run .# --impure --override-input jank-src path:/tmp/jank-patched-nogit
{
  description = "Minimal repro of jank bzt-xa8 concurrent-JIT race";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # Known-bad jank source tree (submodules required by the build). flake=false
    # so .outPath is the raw source — overridable to a local path for the fix.
    jank-src = {
      url = "git+https://github.com/jank-lang/jank.git?submodules=1";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, jank-src, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };

      # jank built from the pinned source with the cached llvmPackages_22.
      jank-bin = pkgs.callPackage ./pkgs/jank {
        llvmPackages_22 = pkgs.llvmPackages_22;
        src = jank-src;
      };

      # Self-contained dir holding repro.jank, used as --module-path.
      repro-src = pkgs.runCommand "jank-xa8-repro-src" { } ''
        mkdir -p $out
        cp ${./repro.jank} $out/repro.jank
      '';

      # The runnable repro: a thin wrapper that runs `jank run-main` over repro.jank.
      repro = pkgs.runCommand "jank-xa8-repro"
        {
          nativeBuildInputs = [ pkgs.makeWrapper ];
          meta.mainProgram = "jank-xa8-repro";
        }
        ''
          mkdir -p $out/bin
          makeWrapper ${jank-bin}/bin/jank $out/bin/jank-xa8-repro \
            --add-flags "run-main" \
            --add-flags "--module-path" \
            --add-flags "${repro-src}" \
            --add-flags "repro"
        '';
    in
    {
      packages.${system} = {
        default = repro;
        repro = repro;
        jank = jank-bin;
      };
    };
}
