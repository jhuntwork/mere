# Container image releases

Mere publishes two Docker Hub images for Linux `amd64` and `arm64`:

| Image | Contents |
| --- | --- |
| `docker.io/mere/base` | Mere, BusyBox, and the Mere Linux CA bundle |
| `docker.io/mere/ci` | The base image plus the build toolchain, including the pinned Zig version |

Use `v<version>` to select a particular Mere release. The `latest` tags track
GitHub's latest release once both images have been published for it. For CI and
other repeatable builds, pin a version tag or a manifest digest.

## Registry credentials

Configure the following GitHub Actions repository secrets in `jhuntwork/mere`:

- `DOCKERHUB_USERNAME`: the publisher's Docker Hub login.
- `DOCKERHUB_TOKEN`: a token with read and push access to `mere/base` and
  `mere/ci`. The workflow does not require delete access.

## Publication

The release workflow invokes **Publish Mere images** after publishing the
binary release. The base build checks the release binary against `SHA256SUMS`
and installs BusyBox and `ca-certs` into a clean Mere root. The CI image builds
from that run's base image. Both images are smoke-tested on native runners for
each architecture.

The workflow pushes per-architecture staging tags, then publishes the two
multi-architecture version indexes from those digests. It does not replace an
existing version tag with different images. After verifying both version indexes,
it updates `latest` if the version is GitHub's latest release. Publishing an
older release does not change `latest`.

## Manual runs and recovery

To publish images for an existing stable release, run **Publish Mere images**
from `main` and enter the release version without the `v` prefix. The release
must be public and contain both Linux binaries and `SHA256SUMS`.

If the final publication job fails, rerun the failed jobs in the same workflow
run to reuse the staged architecture images. The binary release is unaffected.
Staging tags can be removed after the version indexes have been published.

## CI image pins

Mere and Mere Linux consume `mere/ci` by stable version and multi-architecture
manifest digest. The repository Renovate configuration groups all Actions job
container pins for that image in one pull request per repository and excludes
staging and `latest` tags. Enable Renovate for both repositories to receive these
updates. Review the CI results before merging; the image update is not
merged automatically. Each Mere release therefore builds with a previously
reviewed CI image.
