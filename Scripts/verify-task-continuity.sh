#!/bin/bash
# Invoked inside run-isolated-verify.sh. Runs synthetic engineering checks only.
set -euo pipefail
: "${ZIVVI_DERIVED_DATA:?Use run-isolated-verify.sh}" "${ZIVVI_FIXTURE_DIR:?}" "${ZIVVI_RESULT_BUNDLE:?}" "${ZIVVI_EVIDENCE_OUT:?}"
group="${1:-workbench}"
case "$group" in
    workbench)
        suites=(ContinuityAcceptanceTests WorkContinuityTests WorkContinuationTests TaskWorkspaceTests TaskMCPTests TaskWorkbenchIntegrationTests TaskDashboardTests GuidanceJournalTests SemanticGuidanceTests GuidancePresentationTests WorkHistoryNavigationTests CanonicalHistoryStoreTests SessionHistoryCaptureTests ACPRemoteHistoryDeletionTests ACPApprovalSettlementTests WorkspaceTests WorkbenchTests Workbench20Tests/testGitRealRepoNetHeadStatsNoDoubleCountingAndDiffCommits)
        ;;
    runtime) suites=(SessionHandoffTests ACPRuntimeTests ACPWorkspaceTests) ;;
    *) echo "Expected workbench or runtime" >&2; exit 2 ;;
esac
mkdir -p "$ZIVVI_DERIVED_DATA"
package_args=()
if [[ -n "${ZIVVI_SWIFTPM_CACHE:-}" ]]; then
    cp -Rc "$ZIVVI_SWIFTPM_CACHE" "$ZIVVI_DERIVED_DATA/SourcePackages"
    package_args=(-skipPackageUpdates -disableAutomaticPackageResolution)
fi
config="$ZIVVI_FIXTURE_DIR/diagnostics.json"
plutil -create xml1 "$config"
plutil -insert '--state-dir' -string "$ZIVVI_FIXTURE_DIR" "$config"
plutil -insert test-store-root -string "$ZIVVI_FIXTURE_DIR/test-stores" "$config"
plutil -convert json "$config"
binary="$ZIVVI_DERIVED_DATA/Build/Products/Debug/Zivvi.app"
trap '/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -u "$binary" >/dev/null 2>&1 || true' EXIT
filters=()
for suite in "${suites[@]}"; do filters+=("-only-testing:ZivviTests/$suite"); done
status=0
xcodebuild -project Zivvi.xcodeproj -scheme Zivvi -destination 'platform=macOS' \
    ${package_args[@]+"${package_args[@]}"} -derivedDataPath "$ZIVVI_DERIVED_DATA" -resultBundlePath "$ZIVVI_RESULT_BUNDLE" \
    -parallel-testing-enabled NO ZIVVI_BUNDLE_IDENTIFIER="ai.yuzio.zivvi.phase6-$group" \
    ZIVVI_DIAGNOSTICS_CONFIG="$config" test "${filters[@]}" || status=$?
[[ -d "$ZIVVI_RESULT_BUNDLE" ]] || { echo "Missing result bundle" >&2; exit 1; }
xcrun xcresulttool get test-results summary --path "$ZIVVI_RESULT_BUNDLE" > "$ZIVVI_EVIDENCE_OUT/tests.json"
if [[ "$group" == workbench ]]; then
    xcrun xcresulttool export attachments --path "$ZIVVI_RESULT_BUNDLE" --output-path "$ZIVVI_EVIDENCE_OUT/previews"
fi
if (( status != 0 )); then exit "$status"; fi
# xcodebuild can silently accept a misspelled test selector.
xcrun xcresulttool get test-results tests --path "$ZIVVI_RESULT_BUNDLE" |
    python3 -c '
import json, sys

def identifiers(node):
    if "nodeIdentifier" in node:
        yield node["nodeIdentifier"]
    for child in node.get("children", []):
        yield from identifiers(child)

ids = {identifier for root in json.load(sys.stdin)["testNodes"] for identifier in identifiers(root)}
missing = [selector for selector in sys.argv[1:]
           if not any(i == selector or i == selector + "()" or i.startswith(selector + "/") for i in ids)]
if missing:
    sys.exit("Missing test selectors: " + ", ".join(missing))
' "${suites[@]}"
