#!/usr/bin/env bash
# Decides whether a push to main still needs a workflow's tests.
#
#   ci-needs-tests.sh <owner/repo> <commit> <workflow file name>
#
# Prints `run=false` when the commit merged a PR whose head has exactly the same
# files and already passed that workflow. Prints `run=true` otherwise, including
# when a lookup fails: when in doubt, test.
set -uo pipefail

repo=$1 commit=$2 workflow=$3

run() {
  echo "$2" >&2
  echo "run=$1"
  exit 0
}

tree() { gh api "repos/$repo/git/commits/$1" --jq .tree.sha; }

head=$(gh api "repos/$repo/commits/$commit/pulls" \
  --jq "[.[] | select(.merge_commit_sha == \"$commit\")][0].head.sha // empty") \
  || run true "Could not look up the PR for $commit."
[ -n "$head" ] || run true "$commit did not come from a PR."

merged_tree=$(tree "$commit") && head_tree=$(tree "$head") \
  || run true "Could not compare $commit with the PR head $head."
[ -n "$merged_tree" ] && [ "$merged_tree" = "$head_tree" ] \
  || run true "$commit differs from the PR head $head."

passed=$(gh api --method GET "repos/$repo/actions/workflows/$workflow/runs" \
  -f head_sha="$head" -f event=pull_request -f status=success --jq '.workflow_runs[0].html_url // empty') \
  || run true "Could not look up $workflow runs for $head."
[ -n "$passed" ] || run true "$workflow has not passed on the PR head $head."

run false "Identical files already passed: $passed"
