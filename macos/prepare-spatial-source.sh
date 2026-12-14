#!/bin/bash
set -euo pipefail

tag=${1:?Expected an upstream release tag}
expected=${2:?Expected an upstream commit}
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && $expected =~ ^[0-9a-f]{40}$ ]]

git fetch --no-tags https://github.com/grapedjuice/ytm-rs.git "refs/tags/$tag"
[[ $(git rev-parse 'FETCH_HEAD^{commit}') == "$expected" ]]

# Keep upstream's publishing workflow out of this fork. Other merge conflicts
# need review before a new build can replace the last working release.
git_bot=(git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com')
if ! "${git_bot[@]}" merge --no-commit --no-ff "$expected"; then
    [[ $(git diff --name-only --diff-filter=U) == .github/workflows/release.yml ]] || exit 1
fi
if git rev-parse --verify -q MERGE_HEAD >/dev/null; then
    git rm --ignore-unmatch -f -- .github/workflows/release.yml
    "${git_bot[@]}" commit --no-edit
fi
