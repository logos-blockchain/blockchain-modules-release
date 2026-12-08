#!/usr/bin/env bash
# Checks the commit that each module's submodule pins, which is the code a
# release builds:
#
#   - The submodule's URL must be https://github.com/<owner>/<repo>, with an
#     owner from ALLOWED_OWNERS below.
#   - The commit must be on that repository's default branch, or a tag of
#     that repository must point at it. A tagged commit that isn't on the
#     default branch passes with a warning, followed by the commits and files
#     it adds to that branch, which may not have been reviewed there.
#   - The commit's metadata.json must be a file, with a plain name and
#     version: the release action puts both into its shell scripts as they
#     are.
#
# The pins are read from the index, so a bump that is staged but not yet
# committed is checked too.
#
# Usage:
#   ./scripts/check-pins.sh [<submodule path>...]   (default: every submodule)
set -euo pipefail

# The GitHub owners whose repositories this catalog releases.
ALLOWED_OWNERS="logos-blockchain logos-co"

cd "$(git rev-parse --show-toplevel)"

# The URL of every submodule, by path.
declare -A urls=()
while read -r key path; do
  name="${key#submodule.}"
  name="${name%.path}"
  urls["$path"]="$(git config --file .gitmodules "submodule.${name}.url")"
done < <(git config --file .gitmodules --get-regexp '^submodule\..*\.path$' || true)

if [ "$#" -gt 0 ]; then
  paths=("$@")
else
  paths=()
  while read -r path; do
    [ -n "$path" ] && paths+=("$path")
  done < <(printf '%s\n' "${!urls[@]}" | sort)
fi
if [ "${#paths[@]}" -eq 0 ]; then
  echo "No submodules to check."
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failed=0
fail() {
  echo "::error::$1"
  failed=1
}

# Prints its input, which is a module repository's own text, such as commit
# subjects and file names, so that GitHub Actions doesn't read any line of
# it as a workflow command.
print_untrusted() {
  if [ "${GITHUB_ACTIONS-}" = true ]; then
    local token
    token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    echo "::stop-commands::$token"
    cat
    echo "::$token::"
  else
    cat
  fi
}

for path in "${paths[@]}"; do
  url="${urls[$path]-}"
  if [ -z "$url" ]; then
    fail "$path is not a submodule in .gitmodules."
    continue
  fi

  mode="" commit=""
  read -r mode commit _ < <(git ls-files --stage -- "$path") || true
  if [ "$mode" != 160000 ]; then
    fail "$path pins no commit."
    continue
  fi

  owner=""
  if [[ "$url" =~ ^https://github\.com/([A-Za-z0-9-]+)/[A-Za-z0-9._-]+$ ]]; then
    owner="${BASH_REMATCH[1]}"
  fi
  if [ -z "$owner" ] || [[ " $ALLOWED_OWNERS " != *" $owner "* ]]; then
    fail "$path comes from $url, which isn't on GitHub under an allowed owner ($ALLOWED_OWNERS)."
    continue
  fi

  # Commits and trees only: enough to tell where the commit is.
  clone="$work/${path//\//_}.git"
  if ! git clone --quiet --bare --filter=blob:none "$url" "$clone"; then
    fail "Couldn't fetch $url, which $path comes from."
    continue
  fi
  default="$(git -C "$clone" symbolic-ref --short HEAD)"

  if ! git -C "$clone" cat-file -e "${commit}^{commit}" 2>/dev/null; then
    fail "$path pins $commit, which is on no branch or tag of $url."
    continue
  fi

  # The name may only hold letters, digits, '.', '_' and '-', the version
  # '+' too, and both must start with a letter or digit. Neither is printed,
  # since either may be anything.
  meta_mode=""
  read -r meta_mode _ < <(git -C "$clone" ls-tree "$commit" -- metadata.json) || true
  if [ "$meta_mode" != 100644 ] && [ "$meta_mode" != 100755 ]; then
    fail "$path has no metadata.json file at $commit."
  elif ! git -C "$clone" cat-file blob "$commit:metadata.json" >"$work/metadata.json"; then
    fail "Couldn't read the metadata.json of $path at $commit."
  elif ! jq -e 'type == "object"' "$work/metadata.json" >/dev/null 2>&1; then
    fail "The metadata.json of $path at $commit isn't a JSON object."
  else
    module_name="$(jq -r '.name | strings' "$work/metadata.json" 2>/dev/null)" || module_name=""
    version="$(jq -r '.version | strings' "$work/metadata.json" 2>/dev/null)" || version=""
    if ! [[ "$module_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      fail "The name in the metadata.json of $path at $commit isn't a plain string."
    fi
    if ! [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9.+_-]*$ ]]; then
      fail "The version in the metadata.json of $path at $commit isn't a plain string."
    fi
  fi

  if git -C "$clone" merge-base --is-ancestor "$commit" "$default"; then
    echo "$path pins $commit, which is on $default."
    continue
  fi
  tags="$(git -C "$clone" tag --points-at "$commit" | paste -sd ' ' -)"
  if [ -z "$tags" ]; then
    fail "$path pins $commit, which is neither on $default nor tagged in $url."
    continue
  fi
  echo "::warning::$path pins $commit, tagged $tags, which isn't on $default of $url. What it adds to $default is listed below."
  if base="$(git -C "$clone" merge-base "$commit" "$default")"; then
    {
      git -C "$clone" log --format='  %h %an: %s' "$base..$commit"
      git -C "$clone" diff --stat "$base" "$commit" | sed 's/^/ /'
    } | print_untrusted
  fi
done

exit "$failed"
