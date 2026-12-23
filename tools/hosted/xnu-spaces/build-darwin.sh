#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On macOS (the hosted one, or another with Xcode's tools): build xnu-spaces next to this script.
set -euo pipefail
cd "$(dirname "$0")"
xcrun clang -arch arm64 -mmacosx-version-min=27.0 -fobjc-arc -O2 -Wall -Wextra -Werror -Wno-unused-parameter \
	-framework AppKit -framework ApplicationServices -o xnu-spaces xnu-spaces.m
codesign --force --sign - --identifier org.xnulinux.spaces xnu-spaces
echo "built $(pwd)/xnu-spaces"
