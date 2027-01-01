#!/bin/bash
# Run once on the Mac used for local builds. No trust settings are changed.
set -euo pipefail
cd "$(dirname "$0")"
source kit/signing.sh
xr_find_identity
if [[ -n "$xr_identity" ]]; then
    echo "Identity '$xr_name' already exists. No key was created."
    exit 0
fi

# Send key material directly to the login keychain importer. No key files,
# shell variables, shared passphrases, or temporary archives are needed.
/usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
    -subj "/CN=$xr_name" -addext basicConstraints=critical,CA:false \
    -addext keyUsage=critical,digitalSignature -addext extendedKeyUsage=critical,codeSigning \
    -keyout /dev/stdout |
    /usr/bin/swift -suppress-warnings import-signing-identity.swift
xr_find_identity
[[ -n "$xr_identity" ]] || { xr_error "No matching identity found."; exit 1; }
echo "Created '$xr_name' in the login keychain."
