#!/bin/sh
# Fetch the pinned TypeScript 7 (tsgo) reference into tsgo/ and verify it.
#
#   oracle/fetch-tsgo.sh            fetch (if needed) and verify reference_sha256
#   oracle/fetch-tsgo.sh --print    also print the computed hash (for a pin move)
#   oracle/fetch-tsgo.sh --no-verify  fetch only (moving the pin: see oracle/README.md)
#
# The pin lives in oracle/baseline.lock:
#   reference_commit        microsoft/TypeScript commit (a release tag's commit)
#                           whose tsc/testdata/baselines/reference/submodule/
#                           {compiler,conformance}/*.types are the reference
#   reference_cases_commit  the tsc/_submodules/TypeScript gitlink at that commit:
#                           the tests/cases sources (read for // @option lines)
#   reference_sha256        see "reference_sha256 recipe" in oracle/README.md
#
# Only the needed paths are downloaded (sparse, blobless, depth 1): ~120 MB.
set -eu
cd "$(dirname "$0")/.."

lock=oracle/baseline.lock
val() { awk -v k="$1" '$1 == k { print $2 }' "$lock"; }
commit=$(val reference_commit)
cases=$(val reference_cases_commit)
want=$(val reference_sha256)
verify=1
print=0
for a in "$@"; do
  case "$a" in
    --no-verify) verify=0 ;;
    --print) print=1 ;;
    *) echo "usage: $0 [--print] [--no-verify]" >&2; exit 2 ;;
  esac
done

url=https://github.com/microsoft/TypeScript.git
base=tsc/testdata/baselines/reference/submodule

sparse_fetch() {
  dir=$1 rev=$2
  shift 2
  # Reuse an existing checkout only at the right commit with no local edits.
  if [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)" = "$rev" ] &&
    git -C "$dir" diff --quiet 2>/dev/null; then
    return 0
  fi
  rm -rf "$dir"
  git init -q "$dir"
  git -C "$dir" remote add origin "$url"
  git -C "$dir" sparse-checkout set --no-cone "$@"
  git -C "$dir" fetch -q --depth 1 --filter=blob:none origin -- "$rev"
  git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
}

sparse_fetch tsgo/baselines "$commit" \
  "/$base/compiler/*.types" "/$base/conformance/*.types" \
  /tsc/testdata/submoduleAccepted.txt

gitlink=$(git -C tsgo/baselines ls-tree HEAD tsc/_submodules/TypeScript | awk '{ print $3 }')
if [ "$gitlink" != "$cases" ]; then
  echo "error: reference_cases_commit $cases is not the tsc/_submodules/TypeScript gitlink ($gitlink) at $commit" >&2
  exit 1
fi

sparse_fetch tsgo/cases "$cases" /tests/cases/compiler/ /tests/cases/conformance/

got=$(cd "tsgo/baselines/$base" &&
  find compiler conformance -maxdepth 1 -type f -name '*.types' | LC_ALL=C sort | tr '\n' '\0' |
  xargs -0 shasum -a 256 | shasum -a 256 | cut -d' ' -f1)

[ "$print" = 1 ] && echo "$got"
if [ "$verify" = 1 ] && [ "$got" != "$want" ]; then
  echo "error: tsgo reference hashes to $got, oracle/baseline.lock pins $want" >&2
  exit 1
fi
echo "tsgo reference ready: $commit ($(cd "tsgo/baselines/$base" && find compiler conformance -maxdepth 1 -type f -name '*.types' | wc -l | tr -d ' ') .types)"
