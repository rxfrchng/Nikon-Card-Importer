#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
project_root="${script_dir:h}"
project_path="${project_root}/NikonCardImporter.xcodeproj"
. "${script_dir}/stage-c-path-safety.zsh"
scheme="NikonCardImporter"
configuration="${NIKON_STAGE_C_CONFIGURATION:-Debug}"
derived_data="$(stage_c_canonical_path "${NIKON_STAGE_C_DERIVED_DATA:-/private/tmp/NikonCardImporter-StageC-Signed}")"
profile_output_dir="${derived_data}/ProfileData"
profile_output_pattern="${profile_output_dir}/NikonCardImporter-%p-%m.profraw"
acknowledgement="--nikon-stage-c-ack=STAGE-C-ACCEPTANCE-COPY-TO-SCRATCH-NO-EJECT"
scratch_root="${HOME}/Pictures/NikonCardImporter-Acceptance"
database_path="${HOME}/Library/Application Support/Nikon Card Importer Acceptance/ImportHistory.sqlite"

: "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM in this shell to the configured Personal Team identifier. It is passed only to xcodebuild and is not stored.}"
stage_c_require_profile_outside_project "${project_root}" "${profile_output_dir}"

case "${configuration}" in
    Debug|Release) ;;
    *)
        print -u2 "NIKON_STAGE_C_CONFIGURATION must be Debug or Release."
        exit 64
        ;;
esac

if [[ -n "$(/usr/bin/git -C "${project_root}" status --porcelain)" ]]; then
    print -u2 "Stage C launch refused: the source tree is not clean. Commit or otherwise resolve every reviewed change first."
    exit 65
fi

reviewed_head="$(/usr/bin/git -C "${project_root}" rev-parse HEAD)"
if [[ -n "${NIKON_STAGE_C_EXPECTED_HEAD:-}" && "${reviewed_head}" != "${NIKON_STAGE_C_EXPECTED_HEAD}" ]]; then
    print -u2 "Stage C launch refused: HEAD ${reviewed_head} does not match expected HEAD ${NIKON_STAGE_C_EXPECTED_HEAD}."
    exit 65
fi

print "Reviewed source HEAD: ${reviewed_head}"
print "Building a fresh ${configuration} app from the clean current source tree."

/usr/bin/xcodebuild \
    -project "${project_path}" \
    -scheme "${scheme}" \
    -configuration "${configuration}" \
    -derivedDataPath "${derived_data}" \
    DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM}" \
    CODE_SIGN_STYLE=Automatic \
    clean build

app_path="${derived_data}/Build/Products/${configuration}/NikonCardImporter.app"
binary_path="${app_path}/Contents/MacOS/NikonCardImporter"
if [[ ! -d "${app_path}" || ! -x "${binary_path}" ]]; then
    print -u2 "The fresh Stage C build product was not found at: ${app_path}"
    exit 66
fi

/usr/bin/codesign --verify --deep --strict --verbose=2 "${app_path}"
/bin/mkdir -p -- "${profile_output_dir}"

post_build_head="$(/usr/bin/git -C "${project_root}" rev-parse HEAD)"
if [[ "${post_build_head}" != "${reviewed_head}" || -n "$(/usr/bin/git -C "${project_root}" status --porcelain)" ]]; then
    print -u2 "Stage C launch refused: the source tree or HEAD changed during the build."
    exit 65
fi

print "STAGE C ACCEPTANCE MODE"
print "Source HEAD: ${reviewed_head}"
print "App: ${app_path}"
print "Scratch root: ${scratch_root}"
print "Database: ${database_path}"
print "LLVM profile output: ${profile_output_pattern}"
print "Ejection policy: automatic and explicit ejection suppressed"
print "The app will stop before monitoring and require the in-app Stage C acknowledgement."

LLVM_PROFILE_FILE="${profile_output_pattern}" \
NIKON_IMPORTER_MODE=acceptance \
    "${binary_path}" \
    "${acknowledgement}"
