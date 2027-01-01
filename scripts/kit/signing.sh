# Shared by the build and kit installer. Call with bash and set -euo pipefail.
xr_keychain="$HOME/Library/Keychains/login.keychain-db"
xr_name="XRealDesk Local Signing"
xr_target="/Applications/XRealDesk.app"

xr_error() {
    echo "XRealDesk: $*" >&2
}

xr_find_identity() {
    local certs identities
    xr_identity=""
    # -a makes a no-match query succeed with empty output. Other keychain
    # errors must stop the build instead of silently switching identities.
    certs=$(/usr/bin/security find-certificate -a -c "$xr_name" -Z "$xr_keychain") || return 1
    [[ -n "$certs" ]] || return 0
    # Without -v, find-identity lists all matching keys, including local
    # non-trusted identities. We never change trust settings.
    identities=$(/usr/bin/security find-identity -p codesigning "$xr_keychain") || return 1
    xr_identity=$(awk -F'"' -v name="$xr_name" '$2 == name {print $1}' <<<"$identities" | awk '{print $2}' | sort -u | tr A-F a-f)
    [[ "$xr_identity" =~ ^[A-Fa-f0-9]{40}$ ]] || { xr_error "Missing or ambiguous signing key. Check the login keychain."; return 1; }
    [[ $(awk '/^SHA-1 hash: / {print tolower($3)}' <<<"$certs") == "$xr_identity" ]] ||
        { xr_error "Signing certificate does not match the key, or duplicates exist."; return 1; }
    /usr/bin/security find-certificate -p -c "$xr_name" "$xr_keychain" |
        /usr/bin/openssl x509 -checkend 0 -noout >/dev/null || { xr_error "Check certificate validity."; return 1; }
}

xr_requirement() {
    /usr/bin/codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'
}

xr_verify() {
    local app="$1" req='identifier "com.xrealdesk.app"'
    [[ -d "$app" && ! -L "$app" && -x "$app/Contents/MacOS/XRealDesk" ]] || { xr_error "Invalid app at $app"; return 1; }
    [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == com.xrealdesk.app ]] || { xr_error "Unexpected bundle ID."; return 1; }
    /usr/bin/codesign --verify --strict --deep -R="$req" "$app"
}

xr_verify_build() {
    local app="$1" current
    xr_verify "$app" || return 1
    if [[ -n "$xr_identity" ]]; then
        current=$(xr_requirement "$app") || return 1
        [[ "$current" == "identifier \"com.xrealdesk.app\" and certificate leaf = H\"$xr_identity\"" ]] ||
            { xr_error "Local signature missing or changed. Rebuild from trusted source on this Mac."; return 1; }
        /usr/bin/codesign --verify --strict -R="$current" "$app" || return 1
    fi
}

xr_verify_update() {
    local app="$1" previous current
    xr_verify_build "$app" || return 1
    if [[ -e "$xr_target" || -L "$xr_target" ]]; then
        xr_verify "$xr_target" || return 1
        # An ad-hoc install can migrate once. A certificate-signed install must
        # keep its original designated requirement, even if the key disappears.
        if ! /usr/bin/codesign -dv "$xr_target" 2>&1 | grep -Fx 'Signature=adhoc' >/dev/null; then
            previous=$(xr_requirement "$xr_target") || return 1
            current=$(xr_requirement "$app") || return 1
            [[ -n "$previous" && "$current" == "$previous" ]] ||
                { xr_error "Signing identity would change. Keeping the installed app."; return 1; }
            /usr/bin/codesign --verify --strict -R="$previous" "$app" || return 1
        fi
    fi
}

xr_sign_build() {
    local app="$1"
    xr_find_identity || return 1
    if [[ -n "$xr_identity" ]]; then
        /usr/bin/codesign --force --options runtime --timestamp=none --keychain "$xr_keychain" --sign "$xr_identity" "$app" || return 1
    else
        echo "No local key. Ad-hoc builds may need new permissions. See scripts/make-signing-cert.sh." >&2
        /usr/bin/codesign --force --sign - "$app" || return 1
    fi
    xr_verify_build "$app"
}

xr_trash() {
    [[ -e "$1" || -L "$1" ]] || return 0
    if [[ -x /usr/bin/trash ]]; then
        /usr/bin/trash -s "$1"
    else
        # Foundation fallback for older releases that lack /usr/bin/trash.
        /usr/bin/osascript -l JavaScript -e 'ObjC.import("Foundation");
            function run(args) {
                const url = $.NSURL.fileURLWithPath(args[0]);
                if (!$.NSFileManager.defaultManager.trashItemAtURLResultingItemURLError(url, null, null))
                    throw Error("Could not move the previous item to Trash");
            }' "$1"
    fi
}

xr_install() (
    local source="$1" stage i running='^/Applications/XRealDesk[.]app/Contents/MacOS/XRealDesk$'
    xr_find_identity || return 1
    xr_verify_update "$source" || return 1
    stage=$(mktemp -d "${xr_target%/*}/.XRealDesk-install.XXXXXX") || return 1
    # Use a subshell so the caller's EXIT trap remains intact. Never discard
    # the previous app if rollback itself failed.
    trap 'if [[ -e "$stage/previous.app" ]]; then
              xr_error "Previous version saved at $stage/previous.app"
          else
              xr_trash "$stage"
          fi' EXIT
    /usr/bin/ditto --norsrc "$source" "$stage/XRealDesk.app" || return 1
    xr_verify_update "$stage/XRealDesk.app" || return 1
    if [[ "$xr_target" == /Applications/XRealDesk.app ]] && /usr/bin/pgrep -f "$running" >/dev/null; then
        /usr/bin/osascript -e 'tell application "/Applications/XRealDesk.app" to quit' || return 1
        for ((i=0; i<50; i++)); do
            /usr/bin/pgrep -f "$running" >/dev/null || break
            sleep 0.1
        done
        if /usr/bin/pgrep -f "$running" >/dev/null; then
            xr_error "Quit XRealDesk before installing."
            return 1
        fi
    fi
    if [[ -d "$xr_target" ]]; then
        /bin/mv "$xr_target" "$stage/previous.app" || return 1
    fi
    if ! /bin/mv "$stage/XRealDesk.app" "$xr_target" || ! xr_verify "$xr_target"; then
        if [[ -d "$xr_target" && ! -e "$stage/XRealDesk.app" ]]; then
            /bin/mv "$xr_target" "$stage/XRealDesk.app" || return 1
        fi
        if [[ -d "$stage/previous.app" ]]; then
            /bin/mv "$stage/previous.app" "$xr_target" || return 1
        fi
        xr_error "Update failed. No changes made."
        return 1
    fi
    trap - EXIT
    if ! xr_trash "$stage"; then
        xr_error "Update succeeded. Could not move the backup folder to Trash: $stage"
    fi
)
