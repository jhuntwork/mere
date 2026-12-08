# Release container images

Mere publishes `docker.io/mere/base` (Mere, BusyBox and CA certificates) and
`docker.io/mere/ci` (the base image plus the pinned Zig and other build tools).
Both version tags and `latest` are Linux amd64/arm64 image indexes.

## Registry setup

Set two GitHub Actions repository secrets on `jhuntwork/mere`:

- `DOCKERHUB_USERNAME`: Docker Hub login for the publisher.
- `DOCKERHUB_TOKEN`: a Docker Hub token with read/push access to `mere/base`
  and `mere/ci`. Use a dedicated publisher that has access to those repositories;
  the workflow does not need registry deletion privileges.

## Publication and retries

After a complete binary release, `Release Mere` calls `Publish Mere images`.
The image workflow checks that the release is public and contains both binaries
and `SHA256SUMS`. The base Dockerfile uses the matching release binary and checks
its SHA-256 before running it. It installs BusyBox and `ca-certs` into a clean
staging root instead of copying Alpine's trust bundle. The CI image builds on
that run's base image, not on a floating Docker Hub tag.

Both architectures build and smoke-test natively before publication. The jobs
push run-specific architecture tags; the final job combines their digests into
`v<version>` indexes. An existing version tag is accepted only when its two
architecture digests match the tested images. `latest` advances only after both
versioned indexes have been verified and only for the current GitHub latest
release. Older backfills don't move it.

For a version that was published before the image workflow existed, run
`Publish Mere images` on `main` with the version without `v` (for example,
`0.25.0`). If only the final publication job fails, rerun failed jobs in the
same run to reuse the tested architecture images. A new run that produces
different digests will not replace an existing version tag. Staging tags can be
removed manually after publication is complete. The binary release remains
published if an image job fails.

Mere Linux and other consumers should update their pinned CI image separately,
after both architecture images are available.
