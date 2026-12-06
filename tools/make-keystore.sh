#!/usr/bin/env bash
# Creates the Android release signing key and wires it into the Gradle build.
#
# KEEP THE .jks FILE AND ITS PASSWORDS SAFE. Android identifies an app by its
# signing key: if you lose it you cannot ship an update over an existing install
# — you can only uninstall and start again (losing on-device data).
set -euo pipefail
cd "$(dirname "$0")/.."

JKS="android/trove-release.jks"
PROPS="android/key.properties"

if [ -f "$JKS" ]; then
  echo "Keystore already exists at $JKS — leaving it alone."
  exit 0
fi

PASS="${TROVE_KEYSTORE_PASSWORD:-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)}"

keytool -genkeypair \
  -keystore "$JKS" \
  -alias trove \
  -keyalg RSA -keysize 4096 -validity 10000 \
  -storepass "$PASS" -keypass "$PASS" \
  -dname "CN=Trove, OU=Personal, O=Trove, L=, ST=, C="

cat > "$PROPS" <<PROPEOF
storePassword=$PASS
keyPassword=$PASS
keyAlias=trove
storeFile=trove-release.jks
PROPEOF

chmod 600 "$JKS" "$PROPS"
echo "Created $JKS and $PROPS"
echo "Back these up. Without them you cannot update the app on a phone that already has it installed."
