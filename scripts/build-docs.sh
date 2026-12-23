#!/bin/bash
# Builds the DocC documentation of every module into one static site at .build/docs/site,
# as GitHub Pages serves it under /VRMKit/:
#   ./scripts/build-docs.sh
#
# It drives docc directly rather than through swift-docc-plugin, which every app
# depending on VRMKit would have to resolve too.
set -euo pipefail

cd "$(dirname "$0")/.."

MODULES=(VRMKit VRMKitRuntime VRMRealityKit)
HOSTING_BASE_PATH="VRMKit"
WORK=".build/docs"
SYMBOL_GRAPHS="$PWD/$WORK/symbol-graphs"
SITE="$WORK/site"

# A scratch path of its own keeps these flags from rebuilding the regular build.
mkdir -p "$SYMBOL_GRAPHS"
swift build --scratch-path "$WORK/build" --target VRMRealityKit \
    -Xswiftc -emit-symbol-graph -Xswiftc -emit-symbol-graph-dir -Xswiftc "$SYMBOL_GRAPHS"

# docc documents every symbol graph it is given, so each module gets only its own.
convert() {
    local module="$1"
    local graphs="$WORK/modules/$module" archive="$WORK/archives/$module.doccarchive"
    rm -rf "$graphs" "$archive"
    mkdir -p "$graphs" "$WORK/archives"
    find "$SYMBOL_GRAPHS" \( -name "$module.symbols.json" -o -name "$module@*.symbols.json" \) \
        -exec cp {} "$graphs" \;
    xcrun docc convert "Sources/$module/$module.docc" \
        --additional-symbol-graph-dir "$graphs" \
        --fallback-display-name "$module" \
        --fallback-bundle-identifier "com.github.tattn.$module" \
        --transform-for-static-hosting \
        --hosting-base-path "$HOSTING_BASE_PATH" \
        --output-path "$archive"
}

archives=()
pids=()
for module in "${MODULES[@]}"; do
    archives+=("$WORK/archives/$module.doccarchive")
    convert "$module" &
    pids+=($!)
done
for pid in "${pids[@]}"; do
    wait "$pid"
done

rm -rf "$SITE"
xcrun docc merge "${archives[@]}" \
    --synthesized-landing-page-name VRMKit \
    --synthesized-landing-page-kind Package \
    --output-path "$SITE"

# The documentation starts one level below the root of the site.
cat > "$SITE/index.html" <<'HTML'
<!DOCTYPE html>
<meta charset="utf-8">
<meta http-equiv="refresh" content="0; url=documentation/">
<title>VRMKit</title>
<a href="documentation/">VRMKit documentation</a>
HTML
