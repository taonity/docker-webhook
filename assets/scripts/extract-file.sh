#!/bin/bash

set -euo pipefail

if [ "$#" -ne 3 ]; then
    echo "Usage: $0 IMAGE SOURCE_PATH DESTINATION_PATH" >&2
    exit 2
fi

IMAGE=$1
SOURCE_PATH=$2
DESTINATION_PATH=$3

case "$SOURCE_PATH" in
    ""|/*|.|..|../*|*/../*|*/..)
        echo "ERROR! Source path must be a relative path without parent traversal" >&2
        exit 1
        ;;
esac

if [ -L "$DESTINATION_PATH" ]; then
    echo "ERROR! Extraction destination must not be a symlink" >&2
    exit 1
fi

mkdir -p "$DESTINATION_PATH"
DESTINATION_PATH=$(cd "$DESTINATION_PATH" && pwd -P)

CONTAINER_ID=$(docker create "$IMAGE")
cleanup() {
    if [ -n "$CONTAINER_ID" ]; then
        docker rm "$CONTAINER_ID" >/dev/null
    fi
}
trap cleanup EXIT

docker cp "$CONTAINER_ID:$SOURCE_PATH" "$DESTINATION_PATH"

EXTRACTED_PATH="$DESTINATION_PATH/$(basename "$SOURCE_PATH")"
if [ ! -d "$EXTRACTED_PATH" ] || [ -L "$EXTRACTED_PATH" ]; then
    echo "ERROR! Extracted source must be a real directory" >&2
    exit 1
fi

if find "$EXTRACTED_PATH" -type l -print -quit | grep -q .; then
    echo "ERROR! Extracted source must not contain symlinks" >&2
    exit 1
fi
