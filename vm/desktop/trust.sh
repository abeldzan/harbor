#!/bin/sh
# Makes a Linux desktop trust Harbor's certificate authority, so https:// names open without a warning. Runs as root each
# time it starts (DesktopSetup.macNames), from the folder Harbor shares, which has the certificate. It vouches for
# harbor.local names only. Browsers have lists of their own, which they read from these places even if installed later.
# First the key Harbor logs in with: an imported desktop has a new one, as whoever has the file it's from has the old one.
key=$(dirname "$0")/key.pub keys=/root/.ssh/authorized_keys
if [ -s "$key" ] && [ -s $keys ] && ! grep -qxF "$(cat "$key")" $keys; then sed -i '/ harbor$/d' $keys && cat "$key" >> $keys; fi

ca=$(dirname "$0")/harbor-ca.crt
[ -s "$ca" ] || exit 0
put() { cmp -s "$1" "$2" || { mkdir -p "${2%/*}" && cp "$1" "$2" && chmod 644 "$2"; }; }

# The system's list: Debian and Ubuntu, Fedora, Arch.
if command -v update-ca-certificates >/dev/null; then set -- /usr/local/share/ca-certificates/harbor-ca.crt update-ca-certificates
elif [ -d /etc/pki/ca-trust/source/anchors ]; then set -- /etc/pki/ca-trust/source/anchors/harbor-ca.crt update-ca-trust
else set -- /etc/ca-certificates/trust-source/anchors/harbor-ca.crt update-ca-trust; fi
cmp -s "$ca" "$1" || { put "$ca" "$1" && "$2"; }

# Firefox. Ubuntu's, a snap, sees only this folder of the system's. A policy file somebody else wrote stays.
f=/etc/firefox/policies
put "$ca" $f/harbor-ca.crt
[ -e $f/policies.json ] || echo "{\"policies\": {\"Certificates\": {\"Install\": [\"$f/harbor-ca.crt\"]}}}" > $f/policies.json

# Chrome, Chromium (Ubuntu's snap has its own folder), Edge and Brave.
der=$(sed '/-----/d' "$ca" | tr -d '\r\n')
for d in /etc/opt/chrome /etc/chromium /etc/chromium-browser /etc/opt/edge /etc/brave; do
    mkdir -p $d/policies/managed && echo "{\"CACertificates\": [\"$der\"]}" > $d/policies/managed/harbor.json
done
