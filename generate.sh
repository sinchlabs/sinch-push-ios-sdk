#!/bin/bash
# Regenerates the SwiftProtobuf messages of SinchPushSDK.
#
# The generated files are renamed after the upstream ones of the chat SDK, so the same message ends up under the same
# name in both places:
#
#   sinch/chat/sdk/v1alpha2/sdk.proto          -> chatSdk.pb.swift
#   sinch/push/sdk/v1beta1/sdk.proto            -> pushSdk.pb.swift
#   sinch/push/events/v1beta1/events.proto      -> events.pb.swift
#
# The relay frames and their full resource types are copied from the chat SDK's generated output.
# The trimmed resource proto is used for imports only.
#
# Requirements: protoc and protoc-gen-swift (protoc 36.2, protoc-gen-swift 1.38.x).
set -euo pipefail

cd "$(dirname "$0")"
ROOT="$(pwd)"
GENERATED="$ROOT/Sources/SinchPushSDK/Transport/Generated"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

protoc \
  --plugin=protoc-gen-swift="$(command -v protoc-gen-swift)" \
  --swift_out="$OUT" \
  --proto_path=Protos \
  Protos/sinch/chat/sdk/v1alpha2/sdk.proto \
  Protos/sinch/push/sdk/v1beta1/sdk.proto \
  Protos/sinch/push/events/v1beta1/events.proto

mv "$OUT/sinch/chat/sdk/v1alpha2/sdk.pb.swift"        "$OUT/sinch/chat/sdk/v1alpha2/chatSdk.pb.swift"
mv "$OUT/sinch/push/sdk/v1beta1/sdk.pb.swift"          "$OUT/sinch/push/sdk/v1beta1/pushSdk.pb.swift"
# Preserve the relay's checked-in generated files.
rsync -a "$OUT/sinch/" "$GENERATED/"

echo "Generated:"
find "$GENERATED" -name "*.swift" | sort
