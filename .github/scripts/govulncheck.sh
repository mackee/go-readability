#!/usr/bin/env bash
# Scan the current source and the latest released binary with govulncheck, and
# keep a single issue in sync with the result. Only vulnerabilities whose
# affected symbols are present in the call graph / binary are reported.
#
# DRY_RUN=1 prints the report instead of touching issues.
set -euo pipefail

repo=mackee/go-readability
title='govulncheck: known vulnerabilities found'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# With -format json govulncheck exits 0 even when it finds something, so a
# non-zero status here is a real failure and stops the script.
govulncheck -format json ./... >"$work/source.json"

tag=$(gh api "repos/$repo/releases/latest" --jq .tag_name)
gh release download "$tag" --repo "$repo" --pattern '*_linux_amd64.tar.gz' --output "$work/release.tar.gz"
tar -xzf "$work/release.tar.gz" -C "$work" readability
govulncheck -mode=binary -format json "$work/readability" >"$work/release.json"

# One row per module: name, version in use, number of vulnerabilities, IDs.
rows() {
  jq -rs '
    [.[] | .finding // empty | select(.trace[0].function)
      | {id: .osv, module: .trace[0].module, version: .trace[0].version}]
    | unique | group_by(.module)[]
    | "| \(.[0].module) | \(.[0].version) | \(length) | \(map("[\(.id)](https://pkg.go.dev/vuln/\(.id))") | join(", ")) |"
  ' "$1"
}

section() {
  local heading=$1 rows=$2 action=$3
  printf '## %s\n\n' "$heading"
  if [[ -z $rows ]]; then
    printf 'No reachable vulnerabilities.\n\n'
    return
  fi
  printf '%s\n\n| Module | Version | Count | IDs |\n|---|---|---|---|\n%s\n\n' "$action" "$rows"
}

source_rows=$(rows "$work/source.json")
release_rows=$(rows "$work/release.json")
{
  section 'main' "$source_rows" 'Update the modules below. For `stdlib`, update Go in `aqua.yaml`.'
  section "Released binary ($tag)" "$release_rows" 'Publish a new release once `main` is clean.'
} >"$work/body.md"

if [[ -n ${DRY_RUN:-} ]]; then
  cat "$work/body.md"
  exit 0
fi
[[ -z ${GITHUB_STEP_SUMMARY:-} ]] || cat "$work/body.md" >>"$GITHUB_STEP_SUMMARY"

# Filter by author here: "gh issue list --author" does not match app authors.
issue=$(gh issue list --repo "$repo" --state open --limit 1000 --json number,title,author |
  jq -r --arg t "$title" 'map(select(.title == $t and .author.login == "app/github-actions"))[0].number // empty')

if [[ -z $source_rows && -z $release_rows ]]; then
  [[ -z $issue ]] || gh issue close "$issue" --repo "$repo" --comment 'The latest scan found no reachable vulnerabilities.'
elif [[ -n $issue ]]; then
  gh issue edit "$issue" --repo "$repo" --body-file "$work/body.md"
else
  gh issue create --repo "$repo" --title "$title" --body-file "$work/body.md"
fi
