# pkgs/jank/default.nix
#
# Builds the jank runtime/binary from a given source tree using the stable,
# binary-cached llvmPackages_22. This mirrors blazetick's pkgs/jank derivation
# (proven to build a working jank) but takes `src` as a parameter so the jank
# source rev is controlled by the flake input (and is thus --override-input-able).
#
# We deliberately avoid jank's OWN flake here: it uses llvmPackages_git, which
# builds LLVM from source and runs its full test suite (hours). llvmPackages_22
# is binary-cached and builds jank in minutes.
{ src
, lib
, stdenv
, cmake
, ninja
, pkg-config
, git
, fetchFromGitHub
, llvmPackages_22
, boost
, openssl
, zstd
, libedit
, libxml2
, bzip2
, zlib
, glibcLocales
}:

let
  llvmPackages = llvmPackages_22;

  libdwarf-lite-src = fetchFromGitHub {
    owner = "jeremy-rifkin";
    repo = "libdwarf-lite";
    rev = "5e71a74491dddc231664bbcd6a8cf8a8643918e9";
    sha256 = "sha256-qHikjAG5xuuHquqqKGuiDHXVZSlg/MbNp9JNSAKM/Hs=";
  };

  zstd-src = fetchFromGitHub {
    owner = "facebook";
    repo = "zstd";
    rev = "v1.5.7";
    sha256 = "sha256-tNFWIT9ydfozB8dWcmTMuZLCQmQudTFJIkSr0aG7S44=";
  };

  cmakeCxxFlags = lib.concatStringsSep " " [
    (lib.trim (lib.readFile "${llvmPackages.clang}/nix-support/cc-cflags"))
    (lib.trim (lib.readFile "${llvmPackages.clang}/nix-support/libc-crt1-cflags"))
  ];

  cmakeLinkerFlags = lib.concatStringsSep " " [
    (lib.trim (lib.readFile "${llvmPackages.clang}/nix-support/cc-ldflags"))
    "-Wl,-rpath,${llvmPackages.stdenv.cc.libc}/lib"
    "-L${lib.getLib llvmPackages.libllvm.lib}/lib"
    "-L${lib.getLib bzip2}/lib"
    "-L${lib.getLib openssl}/lib"
    "-L${lib.getLib zlib}/lib"
    "-L${lib.getLib zstd}/lib"
    "-L${lib.getLib libedit}/lib"
    "-L${lib.getLib libxml2}/lib"
  ];

in
llvmPackages.stdenv.mkDerivation (finalAttrs: {
  pname = "jank";
  version = "0.1-alpha-git";

  inherit src;

  nativeBuildInputs = [
    llvmPackages.clang
    llvmPackages.libclang.dev
    cmake
    ninja
    git
    pkg-config
  ];

  buildInputs = [
    llvmPackages.libllvm.dev
    boost
    openssl
    zstd
    libedit
    libxml2
    bzip2
    zlib
  ];

  checkInputs = [
    glibcLocales
  ];

  postPatch = ''
    patchShebangs ./compiler+runtime/bin/ar-merge
  '';

  preConfigure = ''
    cmakeFlagsArray+=(
      "-DCMAKE_CXX_FLAGS=${lib.escapeShellArg cmakeCxxFlags}"
      "-DCMAKE_EXE_LINKER_FLAGS=${lib.escapeShellArg cmakeLinkerFlags}"
      "-DCMAKE_SHARED_LINKER_FLAGS=${lib.escapeShellArg cmakeLinkerFlags}"
      "-DCMAKE_MODULE_LINKER_FLAGS=${lib.escapeShellArg cmakeLinkerFlags}"
    )
  '';

  # Disable _FORTIFY_SOURCE to prevent linker errors for substituted
  # memcpy/strcpy/etc. symbols during the phase-1 bootstrap.
  hardeningDisable = [ "fortify" ];

  cmakeBuildDir = "./compiler+runtime/build";
  cmakeDir = "..";
  cmakeFlags = [
    "-DCMAKE_SKIP_RPATH=ON"
    "-DFETCHCONTENT_SOURCE_DIR_LIBDWARF=${libdwarf-lite-src}"
    "-DFETCHCONTENT_SOURCE_DIR_ZSTD=${zstd-src}"
    (lib.cmakeBool "jank_unity_build" true)
    (lib.cmakeBool "jank_test" false)
    (lib.cmakeBool "jank_force_phase_2" true)
  ];

  LC_ALL = "C.UTF-8";

  doCheck = false;

  meta = with lib; {
    description = "The native Clojure dialect on LLVM";
    homepage = "https://jank-lang.org/";
    license = licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "jank";
  };
})
