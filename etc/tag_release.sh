#!/usr/bin/env bash
set -euo pipefail

prefix="v$(date +%Y.%-m.%-d)"

last_tag=$(git tag --list "${prefix}*" --sort=-version:refname | head -n1)

if [[ -z "$last_tag" ]]; then
    patch=0
else
    patch=$((${last_tag##*.} + 1))
fi

tag="$prefix"
if (( patch > 0 )); then
    tag+=".${patch}"
fi

git tag -a "$tag" -m "Release $tag"

echo "Created tag: $tag"
