#!/bin/sh
# Bumps the build number (CURRENT_PROJECT_VERSION) by 1 and the marketing version
# by one minor/patch step (e.g. 1.0 -> 1.1) across iPhone, Watch and Widgets.
# Pass an explicit version to set MARKETING_VERSION directly:
#   tools/bump-version.sh 1.0
set -e
cd "$(dirname "$0")/.."
P=Orbit.xcodeproj/project.pbxproj
current_ver=$(grep -m1 -o 'MARKETING_VERSION = [0-9][0-9.]*;' "$P" | grep -o '[0-9][0-9.]*')
current_build=$(grep -m1 -o 'CURRENT_PROJECT_VERSION = [0-9]*;' "$P" | grep -o '[0-9]*')
next_build=$((current_build + 1))
if [ -n "$1" ]; then
    next_ver="$1"
else
    prefix=${current_ver%.*}
    last=${current_ver##*.}
    next_ver="$prefix.$((last + 1))"
fi
sed -i.bak "s/MARKETING_VERSION = $current_ver;/MARKETING_VERSION = $next_ver;/g; s/CURRENT_PROJECT_VERSION = $current_build;/CURRENT_PROJECT_VERSION = $next_build;/g" "$P"
rm -f "$P.bak"
echo "$current_ver ($current_build) -> $next_ver ($next_build)"
