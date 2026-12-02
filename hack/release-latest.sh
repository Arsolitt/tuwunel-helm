#!/usr/bin/env bash
set -euo pipefail

version="${1-}"
if [ -z "$version" ]; then
  echo "usage: $0 <version>" >&2
  exit 2
fi
version="${version#v}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Validate the shape before the prerelease branch: that branch keys on a
# hyphen, which a non-SemVer string can also carry, and the documented
# contract is exit 2 for anything semver-compare cannot parse.
if ! python3 "$script_dir/semver-compare.py" "$version" "$version" >/dev/null 2>&1; then
  echo "release-latest: ${version} is not SemVer" >&2
  exit 2
fi

# A prerelease is never the repository's Latest release: the workflow keeps
# RCs on their own branch, and this guard keeps a direct call safe too.
case "$version" in
  *-*) echo --latest=false; exit 0 ;;
esac

newest="$(git tag --list 'v*' --sort=-v:refname | grep -Ev -- '-rc\.' | head -n1 || true)"
if [ -z "$newest" ]; then
  echo --latest
  exit 0
fi

set +e
python3 "$script_dir/semver-compare.py" "$version" "${newest#v}"
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  echo --latest
elif [ "$rc" -eq 1 ]; then
  echo "::warning::${version} is older than ${newest#v}; not marking it Latest" >&2
  echo --latest=false
else
  echo "release-latest: ${version} or ${newest#v} is not SemVer" >&2
  exit 2
fi
