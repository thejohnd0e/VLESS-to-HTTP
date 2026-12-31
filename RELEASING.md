# Releasing

1. Merge the changes into `master` and make sure the `test` workflow is green.
2. Pick the version ([semver](https://semver.org/)): bug fixes → patch, new options/features → minor,
   anything that needs users to change their setup → major.
3. Tag and push:
   ```bash
   git checkout master && git pull --ff-only
   git tag -a v1.0.0 -m "v1.0.0"
   git push origin v1.0.0
   ```
4. The `image` workflow tests the tag, publishes the image tags and creates the GitHub Release with the
   list of merged PRs. Edit the release afterwards if something needs a note (e.g. a breaking change).

Only plain `vX.Y.Z` tags are released; other tags (e.g. `v1.1.0-rc1`) are ignored by CI.

## Xray-core updates

The [`image` workflow](.github/workflows/image.yml) checks the latest stable Xray-core release
in `plan` → `Decide what to build`. The step authenticates to the GitHub API with the built-in
`GITHUB_TOKEN` (`contents: read`). No personal access token or extra repository secret is required.

`curl` retries failed requests, including HTTP 403, up to three times after the initial attempt.
Each attempt has a 20-second timeout; the retry window is 90 seconds. If the request still fails
or the returned tag does not match `vX.Y.Z`, the workflow stops before testing or publishing.

- **Daily:** skip the build if GHCR already has the exact application and core version pair.
- **Weekly:** rebuild the newest release for Alpine updates even if the core version is unchanged.
- **Manual:** after a workflow fix reaches `master`, run `gh workflow run image.yml --ref master`
  to rebuild `latest` from the newest release tag. Re-running an old job uses its original commit.

If HTTP 403 persists, check GitHub API rate limits and token permissions. If GHCR reports
`blob unknown to registry` during publication, retry the failed job with `gh run rerun RUN_ID --failed`.
Verify that `latest` and the matching `X.Y.Z-xrayV` tag have the same manifest digest and include
both `linux/amd64` and `linux/arm64`.
