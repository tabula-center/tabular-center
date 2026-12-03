# nixpkgs' SwiftPM, rebuilt with `CompilerPluginSupport` in its ManifestAPI,
# so a Package.swift can declare a `.macro` target.
#
#   nix build ./tabular-center-swift#swiftpm-plugin-support
#   ls result/lib/swift/pm/ManifestAPI
#
# An overrideAttrs, because the manifest API path is baked into the binary.
# PackageDescription is rebuilt with a private interface for the SPI
# CompilerPluginSupport imports, and both modules link into the one library
# the manifest loader names. The build fails unless the module and its symbols
# are there. SwiftPM 6.4 keeps the two modules as siblings under
# Sources/Runtimes/; through 6.3 they sat in Sources/. 6.4's install writes
# swiftmodule directories, and this rebuild replaces them with the flat
# modules the manifest loader has always been given. ARCHITECTURE.md 16,
# "Nix: Swift".
{ pkgs, lib, swiftPkgsSet }:

let
  nmExported =
    if pkgs.stdenv.hostPlatform.isDarwin
    then "nm -gU"
    else "nm -D --defined-only";
  nmDefined =
    if pkgs.stdenv.hostPlatform.isDarwin
    then "nm -U"
    else "nm --defined-only";
in
swiftPkgsSet.swiftpm.overrideAttrs (old: {
  pname = "${old.pname or "swiftpm"}-plugin-support";

  nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.patchelf ];

  postFixup = (old.postFixup or "") + ''
    api="$out/lib/swift/pm/ManifestAPI"
    [ -d "$api" ] || { echo "no ManifestAPI at $api"; exit 1; }

    pd=""
    cps=""
    for candidate in "''${SWIFTPM_SOURCE:-}" "''${sourceRoot:-}" "$NIX_BUILD_TOP/source"; do
      [ -n "$candidate" ] && [ -d "$candidate" ] || continue
      if [ -d "$candidate/Sources/PackageDescription" ] && [ -d "$candidate/Sources/CompilerPluginSupport" ]; then
        pd="$candidate/Sources/PackageDescription"
        cps="$candidate/Sources/CompilerPluginSupport"
        break
      fi
      if [ -d "$candidate/Sources/Runtimes/PackageDescription" ] && [ -d "$candidate/Sources/Runtimes/CompilerPluginSupport" ]; then
        pd="$candidate/Sources/Runtimes/PackageDescription"
        cps="$candidate/Sources/Runtimes/CompilerPluginSupport"
        break
      fi
    done
    if [ -z "$pd" ]; then
      found="$(find "$NIX_BUILD_TOP" -maxdepth 6 -type d -name CompilerPluginSupport -path '*/Sources/*' 2>/dev/null | head -1)"
      if [ -n "$found" ] && [ -d "$(dirname "$found")/PackageDescription" ]; then
        cps="$found"
        pd="$(dirname "$found")/PackageDescription"
      fi
    fi
    if [ -z "$pd" ] || [ -z "$cps" ]; then
      echo "tabular-center: could not find PackageDescription and CompilerPluginSupport under $NIX_BUILD_TOP"
      echo "  This override compiles two modules out of swiftpm's own checkout."
      echo "  Contents of the build directory:"
      ls -1 "$NIX_BUILD_TOP" | head -20
      exit 1
    fi
    echo "tabular-center: PackageDescription sources at $pd"
    echo "tabular-center: CompilerPluginSupport sources at $cps"

    rm -rf \
      "$api/PackageDescription.swiftmodule" \
      "$api/PackageDescription.swiftinterface" \
      "$api/PackageDescription.private.swiftinterface" \
      "$api/CompilerPluginSupport.swiftmodule" \
      "$api/CompilerPluginSupport.swiftinterface" \
      "$api/CompilerPluginSupport.private.swiftinterface"

    shopt -s nullglob
    pd_sources=("$pd"/*.swift)
    cps_sources=("$cps"/*.swift)
    if [ "''${#pd_sources[@]}" -eq 0 ] || [ "''${#cps_sources[@]}" -eq 0 ]; then
      echo "tabular-center: no .swift sources in $pd or $cps"
      exit 1
    fi

    swiftc -suppress-warnings -c -whole-module-optimization \
      -enable-library-evolution -swift-version 5 \
      -package-description-version 999.0 \
      -module-name PackageDescription \
      -emit-module-path "$api/PackageDescription.swiftmodule" \
      -emit-module-interface-path "$api/PackageDescription.swiftinterface" \
      -emit-private-module-interface-path "$api/PackageDescription.private.swiftinterface" \
      -o "$TMPDIR/PackageDescription.o" \
      "''${pd_sources[@]}"

    swiftc -suppress-warnings -c -whole-module-optimization \
      -enable-library-evolution -swift-version 5 \
      -package-description-version 999.0 \
      -module-name CompilerPluginSupport -I "$api" \
      -emit-module-path "$api/CompilerPluginSupport.swiftmodule" \
      -emit-module-interface-path "$api/CompilerPluginSupport.swiftinterface" \
      -o "$TMPDIR/CompilerPluginSupport.o" \
      "''${cps_sources[@]}"

    swiftc -emit-library -o "$api/libPackageDescription.so" \
      "$TMPDIR/PackageDescription.o" "$TMPDIR/CompilerPluginSupport.o"

    [ -e "$api/CompilerPluginSupport.swiftmodule" ] || {
      echo "tabular-center: CompilerPluginSupport.swiftmodule is missing after postFixup"
      exit 1
    }
    ${nmExported} "$api/libPackageDescription.so" > "$TMPDIR/lib.syms"
    if ! grep -q CompilerPluginSupport "$TMPDIR/lib.syms"; then
      echo "tabular-center: libPackageDescription.so defines no CompilerPluginSupport"
      echo "  symbols; the module is findable and will not link."
      ${nmDefined} "$TMPDIR/CompilerPluginSupport.o" > "$TMPDIR/obj.syms" || true
      echo "  CompilerPluginSupport.o: $(grep -c CompilerPluginSupport "$TMPDIR/obj.syms" || true) matching symbol(s)"
      echo "  libPackageDescription.so: $(wc -l < "$TMPDIR/lib.syms") exported symbol(s) in all"
      exit 1
    fi
    echo "tabular-center: $(grep -c CompilerPluginSupport "$TMPDIR/lib.syms") CompilerPluginSupport symbol(s) exported"

    echo "tabular-center: ManifestAPI now holds"
    ls -1 "$api"
  '';
})
