#!/usr/bin/env bash
set -euo pipefail
umask 077

fail() {
    printf '::error::%s\n' "$1" >&2
    exit 1
}

[[ ${BUILD_NUMBER:-} =~ ^[1-9][0-9]*$ ]] || fail 'Enter a positive integer build number.'

for setting in TESTFLIGHT_XCCONFIG_BASE64 IOS_DISTRIBUTION_CERTIFICATE_BASE64 \
    IOS_DISTRIBUTION_CERTIFICATE_PASSWORD IOS_PROVISIONING_PROFILE_BASE64 \
    APP_STORE_CONNECT_KEY_BASE64 APP_STORE_CONNECT_KEY_ID APP_STORE_CONNECT_ISSUER_ID; do
    [[ -n ${!setting:-} ]] || fail "Missing Actions setting: $setting."
done

local_config=Configuration/Local.xcconfig
[[ ! -e $local_config && ! -L $local_config ]] || fail 'The checkout already contains Local.xcconfig.'

work_dir=$(mktemp -d "${RUNNER_TEMP:?}/albumqueue-testflight.XXXXXX")
keychain="$work_dir/signing.keychain-db"
installed_profile=
config_written=false
cleanup() {
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    if [[ -n $installed_profile ]]; then rm -f "$installed_profile"; fi
    if [[ $config_written == true ]]; then rm -f "$local_config"; fi
    rm -rf "$work_dir"
}
trap cleanup EXIT

decode() {
    printf '%s' "${!1}" | base64 -D > "$2" || fail "Invalid Base64 value for $1."
}

config_written=true
decode TESTFLIGHT_XCCONFIG_BASE64 "$local_config"
decode IOS_DISTRIBUTION_CERTIFICATE_BASE64 "$work_dir/signing.p12"
decode IOS_PROVISIONING_PROFILE_BASE64 "$work_dir/app.mobileprovision"
decode APP_STORE_CONNECT_KEY_BASE64 "$work_dir/AuthKey.p8"

security cms -D -i "$work_dir/app.mobileprovision" > "$work_dir/profile.plist" 2> "$work_dir/profile.log" \
    || fail 'The provisioning profile could not be decoded.'

xcode_arguments=(-project AlbumQueue.xcodeproj -scheme AlbumQueue -configuration Release
    -destination 'generic/platform=iOS' -derivedDataPath "$work_dir/DerivedData")
xcodebuild "${xcode_arguments[@]}" -showBuildSettings -json > "$work_dir/settings.json" 2> "$work_dir/settings.log" \
    || fail 'Xcode could not resolve the Release settings.'

profile_uuid=$(python3 - "$work_dir" <<'PY'
import datetime
import json
import pathlib
import plistlib
import re
import sys

directory = pathlib.Path(sys.argv[1])
with (directory / "settings.json").open() as settings_file:
    targets = json.load(settings_file)
settings = next(item["buildSettings"] for item in targets if item["target"] == "AlbumQueue")
with (directory / "profile.plist").open("rb") as profile_file:
    profile = plistlib.load(profile_file)

bundle_id = settings.get("PRODUCT_BUNDLE_IDENTIFIER", "")
team_id = settings.get("DEVELOPMENT_TEAM", "")
uuid = profile["UUID"]
entitlements = profile["Entitlements"]
application_id = entitlements.get("application-identifier", "")
if (
    not bundle_id
    or not team_id
    or not settings.get("SPOTIFY_CLIENT_ID")
    or not settings.get("SPOTIFY_REDIRECT_HOST")
    or team_id not in profile.get("TeamIdentifier", [])
    or application_id.partition(".")[2] != bundle_id
    or not re.fullmatch(r"[0-9a-fA-F-]{36}", uuid)
    or entitlements.get("get-task-allow")
    or profile.get("ProvisionedDevices")
    or profile.get("ProvisionsAllDevices")
    or "com.apple.developer.associated-domains" not in entitlements
    or profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc) <= datetime.datetime.now(datetime.timezone.utc)
):
    sys.exit(1)

with (directory / "ExportOptions.plist").open("wb") as export_options:
    plistlib.dump(
        {
            "destination": "upload",
            "method": "app-store-connect",
            "teamID": team_id,
            "signingStyle": "manual",
            "signingCertificate": "Apple Distribution",
            "provisioningProfiles": {bundle_id: uuid},
            "manageAppVersionAndBuildNumber": False,
            "testFlightInternalTestingOnly": True,
        },
        export_options,
    )
print(uuid)
PY
) || fail 'Use a valid App Store Connect profile matching the Release bundle, team, and Associated Domains capability.'

profile_dir="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$profile_dir"
profile_path="$profile_dir/$profile_uuid.mobileprovision"
[[ ! -e $profile_path ]] || fail 'The provisioning profile already exists on this runner.'
installed_profile=$profile_path
cp "$work_dir/app.mobileprovision" "$installed_profile"

keychain_password=$(openssl rand -hex 24)
{
    security create-keychain -p "$keychain_password" "$keychain" &&
    security unlock-keychain -p "$keychain_password" "$keychain" &&
    security set-keychain-settings -lut 3600 "$keychain" &&
    security import "$work_dir/signing.p12" -k "$keychain" -f pkcs12 -P "$IOS_DISTRIBUTION_CERTIFICATE_PASSWORD" -T /usr/bin/codesign &&
    security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain" &&
    security list-keychains -d user -s "$keychain"
} > "$work_dir/signing.log" 2>&1 || fail 'Signing keychain setup failed. Check the certificate and its password.'

archive="$work_dir/AlbumQueue.xcarchive"
printf 'Archiving AlbumQueue build %s.\n' "$BUILD_NUMBER"
xcodebuild "${xcode_arguments[@]}" -archivePath "$archive" -quiet \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY='Apple Distribution' PROVISIONING_PROFILE_SPECIFIER="$profile_uuid" \
    archive > "$work_dir/archive.log" 2>&1 || fail 'Archive failed. Check the distribution certificate, provisioning profile, and Release settings.'

application="$archive/Products/Applications/AlbumQueue.app"
actual_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$application/Info.plist") \
    || fail 'Could not read the archive build number.'
[[ $actual_build == "$BUILD_NUMBER" ]] || fail 'The archive build number does not match the workflow input.'
codesign --verify --deep --strict "$application" > "$work_dir/verify.log" 2>&1 \
    || fail 'The archived app did not pass signature verification.'

printf 'Uploading build %s to TestFlight.\n' "$BUILD_NUMBER"
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$work_dir/Export" \
    -exportOptionsPlist "$work_dir/ExportOptions.plist" -allowProvisioningUpdates \
    -authenticationKeyPath "$work_dir/AuthKey.p8" -authenticationKeyID "$APP_STORE_CONNECT_KEY_ID" \
    -authenticationKeyIssuerID "$APP_STORE_CONNECT_ISSUER_ID" -quiet \
    > "$work_dir/upload.log" 2>&1 || fail 'Upload failed. Check App Store Connect for an existing build number and verify the API key and app access.'

printf 'Uploaded AlbumQueue build %s. App Store Connect will process the build for internal TestFlight.\n' "$BUILD_NUMBER"
