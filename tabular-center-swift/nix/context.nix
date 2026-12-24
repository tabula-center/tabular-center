# The Swift toolchain and the check builder, per system, threaded through
# this directory as `ctx`. nixpkgs' Swift 6.4 ships Dispatch, Foundation and
# XCTest inside `swift`; the separate corelibs packages exclude Darwin and
# abort evaluation there. The runtime path, NIX_CC and binutils are the rest
# of the arrangement that compiles and runs on Linux and Darwin; each choice,
# and the failure that forced it, is ARCHITECTURE.md 16, "Nix: Swift". A check
# sees this directory, spec/ and .editorconfig.
#
# Linux's libicucore.so records DT_NEEDED on the ICU libraries and exports
# none of their symbols. Foundation's undefined references resolve at load
# time through that chain, and bfd still rejects them at link time. Darwin's
# libicucore re-exports, so the allowance is Linux-only. The manifest loader
# invokes swiftc by the name on PATH, and the driver then looks beside that
# executable for swift and swift-autolink-extract. The wrapper bin therefore
# holds the whole toolchain, with only swiftc rewritten to pass the flag.
{ self, system, nixpkgs, nixpkgs-swift }:

let
  pkgs = import nixpkgs { inherit system; };

  swiftPkgsSet = import nixpkgs-swift { inherit system; };

  inherit (pkgs) lib stdenv;

  wholeCheckout = builtins.pathExists (self.sourceInfo.outPath + "/spec/conformance");
  fromCheckout = path:
    if wholeCheckout
    then path
    else
      throw ''
        tabular-center-swift: this flake's source is not the whole repository,
        so spec/ is out of reach. Check it from a git checkout
        (`nix flake check ./tabular-center-swift`), or through the root flake,
        with Nix 2.26 or later.
      '';

  specSrc = builtins.path { path = fromCheckout ../../spec; name = "tabular-center-spec"; };
  editorconfig = builtins.path { path = fromCheckout ../../.editorconfig; name = "tabular-center-editorconfig"; };
  langSrc = builtins.path { path = ./..; name = "tabular-center-swift-src"; };

  has = {
    swiftLock = builtins.pathExists ./swift-lock.json;
  };

  swiftpmPluginSupport =
    if swiftAvailable && builtins.hasAttr "swiftpm" swiftPkgsSet
    then
      import ./swiftpm-plugin-support.nix {
        inherit pkgs lib swiftPkgsSet;
      }
    else null;

  swiftDeps =
    if has.swiftLock
    then import ./swift-deps.nix { inherit pkgs lib; lockFile = ./swift-lock.json; }
    else null;


  swiftAvailable = stdenv.hostPlatform.isDarwin || builtins.hasAttr "swift" swiftPkgsSet;

  swiftChecked = swiftAvailable;

  swiftIcuLink = pkgs.runCommand "swiftc-icu-link" { } ''
    mkdir -p "$out/bin"
    for tool in ${swiftPkgsSet.swift}/bin/*; do
      name="''${tool##*/}"
      if [ "$name" = swiftc ]; then
        printf '%s\n' '#!${pkgs.runtimeShell}' \
          'exec ${swiftPkgsSet.swift}/bin/swiftc -Xlinker --allow-shlib-undefined "$@"' \
          > "$out/bin/swiftc"
        chmod +x "$out/bin/swiftc"
      else
        ln -s "$tool" "$out/bin/$name"
      fi
    done
  '';

  swiftBase = lib.optionals swiftAvailable [
    swiftPkgsSet.swift
    swiftPkgsSet.binutils
    swiftPkgsSet.stdenv.cc
  ];

  swiftPkgs = swiftBase
    ++ lib.optionals (builtins.hasAttr "swiftpm" swiftPkgsSet) [
      (if swiftpmPluginSupport != null then swiftpmPluginSupport else swiftPkgsSet.swiftpm)
    ]
    ++ lib.optionals (builtins.hasAttr "swift-format" swiftPkgsSet) [ swiftPkgsSet.swift-format ]
    ++ lib.optionals (!stdenv.hostPlatform.isDarwin && swiftAvailable) [ swiftIcuLink ];


  swiftLibraryPath = lib.concatStringsSep ":" (
    lib.concatMap (p: [ "${p}/lib" "${p}/lib/swift/linux" ]) swiftPkgs
  );

  swiftSetup = ''
    export NIX_CC="${pkgs.stdenv.cc}"
    export NIX_CC_USE_RESPONSE_FILE=0
    export LD_LIBRARY_PATH="${swiftLibraryPath}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  '';

  commonInputs = [ pkgs.git pkgs.jq pkgs.just pkgs.graphviz pkgs.nixpkgs-fmt ];

  mkCheck = name: inputs: script:
    pkgs.runCommand "tabular-center-check-${name}"
      {
        nativeBuildInputs = commonInputs ++ inputs;
        NIX_CC = "${pkgs.stdenv.cc}";
        NIX_CC_USE_RESPONSE_FILE = "0";
      }
      ''
        export HOME="$TMPDIR/home"

        export TABULAR_CENTER_OFFLINE=1

        mkdir -p "$HOME"

        mkdir src
        cp -r ${specSrc} src/spec
        cp -r ${langSrc} src/tabular-center-swift
        cp ${editorconfig} src/.editorconfig
        chmod -R u+w src && cd src

        patchShebangs --build . >/dev/null
        ${script}
        touch $out
      '';

  mkShell = name: extra: pkgs.mkShell {
    inherit name;
    packages = commonInputs ++ extra;
    LD_LIBRARY_PATH = swiftLibraryPath;
    NIX_CC_USE_RESPONSE_FILE = "0";
    shellHook = ''
      echo "tabular-center :: ${name}"
      ${lib.optionalString (!swiftAvailable) ''
        echo "  note: no swift toolchain on ${system}; tabular-center-swift/ is skipped."
      ''}
      echo "  swift packages: tabular-center-swift/ (core)  tabular-center-swift/examples/  tabular-center-swift/macros/"
      echo "  cd into one before \`swift build\`, or run ./tools/verify swift"
    '';
  };

in
{
  inherit self system pkgs lib has specSrc langSrc editorconfig swiftAvailable swiftChecked swiftPkgs
    swiftLibraryPath swiftSetup swiftDeps swiftpmPluginSupport swiftIcuLink commonInputs
    mkCheck mkShell;

  toolchain = {
    inputs = lib.optionals swiftChecked (
      lib.optionals (!stdenv.hostPlatform.isDarwin) [ swiftIcuLink ] ++ swiftPkgs
    );
    env = { NIX_CC = "${pkgs.stdenv.cc}"; NIX_CC_USE_RESPONSE_FILE = "0"; };
    setup = lib.optionalString swiftChecked swiftSetup;
    available = swiftChecked;
    libraryPath = swiftLibraryPath;
  };
}
