#!/bin/bash
# Compiles the lights' score and bridge client on their own and runs them against a mock bridge.
# On a Mac the mock speaks HTTPS with a self-signed certificate, as a real bridge does.
set -euo pipefail
cd "$(dirname "$0")/../.."
T=$(mktemp -d)
MOCK=
trap '[ -z "$MOCK" ] || kill $MOCK 2>/dev/null || true; rm -rf "$T"' EXIT
PORT=${PORT:-18443}
swiftc -swift-version 5 -O Ambit/Core/LightScore.swift Ambit/Core/HueBridge.swift Tests/Lights/main.swift -o "$T/test"
if [ "$(uname)" = Darwin ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -subj "/C=NL/O=Philips Hue/CN=001788fffe123456" -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
  python3 Tests/Lights/mock_bridge.py "$PORT" "$T/cert.pem" "$T/key.pem" & MOCK=$!
else
  python3 Tests/Lights/mock_bridge.py "$PORT" & MOCK=$!
fi
sleep 2
"$T/test" "127.0.0.1:$PORT"
