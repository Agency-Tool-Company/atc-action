# atc publish

Publish your build's artifacts to atc-server from CI, and sign them into a
release when you want one.

On a release tag, the action checks your `atc.kdl` or `atc.toml` with
`atc config lint`, uploads the artifacts it declares with `atc ota publish`,
and writes a summary of what it published. With `deliver: true`, it also signs
a release into the channel you name.

It runs on GitHub Actions, [GitLab CI](#gitlab-ci) and
[Bitbucket Pipelines](#bitbucket-pipelines). All three run the same scripts
and follow the same signing rules.

Publishing never moves a device. A release reaches devices only when an
assignment, a pin or a deployment targets it, and that step stays yours.

## Getting started

You need these before you start:

- An org on an atc-server.
- An org signing key, registered with `atc org key register`.
- The `atc` CLI on your computer, logged in to that server with
  `atc auth login`.

Then do these steps:

1. Run the command for your platform. It prints your server, org and role,
   checks the signing key, and prints the commands and the pipeline file with
   your values filled in:

   ```bash
   atc ci github --channel <name>
   ```

   On GitLab CI, run `atc ci gitlab`. On Bitbucket Pipelines, run
   `atc ci bitbucket`. Without `--channel`, the command names the channels of
   your org.

2. Store the two secrets: `ATC_TOKEN`, an operator API key for CI, and
   `ATC_SIGNING_KEY`, the contents of the org key file. Store them in an
   environment that only release tags can use. See
   [Set up the secrets](#set-up-the-secrets) for GitHub, and the
   [GitLab CI](#gitlab-ci) or [Bitbucket Pipelines](#bitbucket-pipelines)
   section for those platforms. On GitHub Actions, a federation rule can
   replace `ATC_TOKEN`. See
   [Publish with no stored token](#publish-with-no-stored-token-preview).

3. Add the pipeline file from your platform's section:
   [GitHub Actions](#usage-on-github-actions), [GitLab CI](#gitlab-ci) or
   [Bitbucket Pipelines](#bitbucket-pipelines). Pin this repository by its
   full 40-character commit SHA. Replace `<install-url>` with the URL of the
   atc installer. The pipeline file that `atc ci` prints holds it, and so
   does the CLI setup page of Deploy.

4. Push a release tag that starts with `v`:

   ```bash
   git tag v1.0.0
   git push origin v1.0.0
   ```

5. Read the result. The summary lists each artifact and the release, with a
   Deploy link when a Deploy URL is known. On GitHub, the summary is the job
   summary, and the step outputs give the release id. On GitLab and
   Bitbucket, the summary is in the job log, and `atc-publish.env` gives the
   outputs.

No device has moved yet. To roll the release out, target it with an
assignment, a pin or a deployment.

## Usage on GitHub Actions

```yaml
# .github/workflows/release.yml
on:
  push:
    tags: ["v*"]

permissions:
  contents: read

jobs:
  publish:
    runs-on: ubuntu-latest
    environment: release
    steps:
      - uses: actions/checkout@v6
      - uses: Agency-Tool-Company/atc-action@<commit-sha>
        with:
          token: ${{ secrets.ATC_TOKEN }}
          signing-key: ${{ secrets.ATC_SIGNING_KEY }}
          org: <org-id>
          channel: stable
          deliver: true
          install-url: <install-url>
          server: <server-url>
```

## Publish with no stored token (preview)

On GitHub Actions, the action can publish with no `ATC_TOKEN` secret. The
job gets an OIDC token from GitHub. `atc` exchanges it at your atc-server for
a short-lived access token. A federation rule on the server names the
repository, the environment and an operator API key. The key stays on the
server, so no API key is in a GitHub secret.

Federation replaces `ATC_TOKEN` only. With `deliver: true`, the job still
needs the `ATC_SIGNING_KEY` secret of the environment.

### Before you start

- The server must have the `oauth-clients` feature for your org. Ask support
  to turn it on.
- Federation works on github.com only. It does not work on GitHub Enterprise
  Server, GitLab CI or Bitbucket Pipelines.
- Use the `nightly` track of `atc` (`atc-track: nightly`). The stable `atc`
  does not read the federation variables yet. The action stops with
  "set atc-track to nightly" when the installed `atc` does not read the
  federation variables.

### Set up the rule

1. Mint an operator key for the rule, as in step 1 of
   [Set up the secrets](#set-up-the-secrets). Use the role `org_operator`, or
   `org_hook_publisher` when the config declares hooks or a module. Do not
   store the key in GitHub. Copy its key id. `atc operator ls` prints it.

2. Create the rule. You need an `org_admin` credential, as for
   `atc operator create`. `gh` must be installed and logged in, because
   `atc` reads the repository id and the owner id with it:

   ```bash
   atc operator federate github --server <server-url> \
     --repo OWNER/NAME --key-id <key-id> --environment release
   ```

   The command prints the rule. The last two lines are the values for the
   job:

   ```text
   ATC_FEDERATION_RULE=<rule-id>
   ATC_FEDERATION_AUDIENCE=https://atc.example.com
   ```

   If the output shows no audience, the server has no canonical public
   origin. Set `ATC_CANONICAL_PUBLIC_ORIGIN` on the server.

3. Store the two values as repository variables, not as secrets. They are
   not secret: the rule admits only jobs of this repository in the
   `release` environment.

   ```bash
   gh variable set ATC_FEDERATION_RULE --body <rule-id>
   gh variable set ATC_FEDERATION_AUDIENCE --body <audience>
   ```

4. Protect the `release` environment. Give it a deployment branch rule that
   allows only release tags, such as `v*`. For a production channel, also
   require a reviewer. The server does not check the branch of the job. A
   rule for an environment admits a job on every branch that the
   environment's protection admits.

### Which events can publish

The server accepts the OIDC token of a job that a `push`,
`workflow_dispatch`, `release` or `schedule` event starts. A tag push is a
`push`. The server refuses every other event, `pull_request` and
`pull_request_target` included.

### The workflow

The job needs `permissions:` with both `contents: read` and
`id-token: write`, as the example below shows. With `id-token: write`, GitHub
gives the job an OIDC token. Without it, the step fails and names that
permission. A `permissions:` block on the job replaces the block of the
workflow, so the job must also name `contents: read` again.

Set `server` to the server of the rule. The step fails without it, because `atc`
sends the OIDC token only to a server that the job names. Omit `token`. A
`token` together with `federation-rule` is an error. So is a non-empty
`ATC_SERVER_TOKEN`, `ATC_CLIENT_SECRET`, `ATC_CLIENT_ID` or `ATC_CLIENT_SCOPE`
in the environment of the job.

The action removes an `ATC_FEDERATION_RULE` or
`ATC_FEDERATION_AUDIENCE` from the environment of the job. It gives `atc` the
values of its own inputs.

```yaml
# .github/workflows/release.yml
on:
  push:
    tags: ["v*"]

permissions:
  contents: read

jobs:
  publish:
    runs-on: ubuntu-latest
    # The rule names this environment.
    environment: release
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@v6
      - uses: Agency-Tool-Company/atc-action@<commit-sha>
        with:
          federation-rule: ${{ vars.ATC_FEDERATION_RULE }}
          federation-audience: ${{ vars.ATC_FEDERATION_AUDIENCE }}
          server: <server-url>
          atc-track: nightly
          signing-key: ${{ secrets.ATC_SIGNING_KEY }}
          org: <org-id>
          channel: stable
          deliver: true
          install-url: <install-url>
      - name: List the devices
        env:
          ATC_SERVER_URL: <server-url>
          ATC_FEDERATION_RULE: ${{ vars.ATC_FEDERATION_RULE }}
          ATC_FEDERATION_AUDIENCE: ${{ vars.ATC_FEDERATION_AUDIENCE }}
        run: atc fleet device ls
```

The action exports no credential to the steps after it. A later step that
runs `atc` sets `ATC_FEDERATION_RULE`, `ATC_FEDERATION_AUDIENCE` and
`ATC_SERVER_URL` in its own `env:`. Then `atc` does its own exchange. The
install step of the action puts `atc` on the `PATH` of the job.

## Inputs

| Input | Required | Description |
|---|---|---|
| `token` | yes, without federation | Operator API key for the org. Omit it with `federation-rule`. A non-empty `ATC_CLIENT_SECRET`, `ATC_CLIENT_ID` or `ATC_CLIENT_SCOPE` in the environment of the job is an error with it. |
| `federation-rule` | with federation | The rule id that `atc operator federate github` printed. See [Publish with no stored token](#publish-with-no-stored-token-preview). |
| `federation-audience` | with federation | The audience that the same command printed, an `https://` URL. |
| `channel` | yes | Server channel, for example `stable`. |
| `install-url` | yes | https URL of the atc installer. `atc ci github` prints it, and so does the CLI setup page of Deploy. The step runs the installer only when `<install-url>.sig.v2` verifies with the Agency release key, so the runner needs OpenSSL 3. |
| `version` | no | Version label. The default is the tag or branch name. |
| `deliver` | no | `true` signs a release into `channel`. The default is `false`. |
| `signing-key` | with `deliver` | The org signing key: the hex contents of `<org>.key`. |
| `org` | with `deliver` | Org id. Otherwise the config's `server` block supplies it. |
| `server` | yes with federation; otherwise yes, unless the job sets `ATC_SERVER_URL` | atc-server URL. With federation, `ATC_SERVER_URL` does not replace it. The config's `server` block does not name it: atc sends the token only to a server that the job names. With no `server` and no `ATC_SERVER_URL`, the step fails before it uses the token. If a private CA signed the server certificate, set `SSL_CERT_FILE` in the job to a file that holds the public roots and your CA. The installer download uses it too. atc does not read the config's `ca-bundle`. |
| `console-url` | no | Base URL of Deploy for the summary link. The default is `server`. A job that sets only `ATC_SERVER_URL` gets no link unless it sets `console-url`. |
| `config` | no | Path to `atc.kdl` or `atc.toml`. The default is upward discovery. |
| `only` | no | Publish only these artifacts. Cannot be used with `deliver`. |
| `wait` | no | `true` waits until each version is available. |
| `atc-track` | no | `stable` (default) or `nightly`. |

## Outputs

| Output | Description |
|---|---|
| `delivery-id` | The release that the run created or reused. |
| `version` | The published version label. |
| `signed` | `true` when this run signed the release. Empty without `deliver`. |
| `console-url` | Deploy link to the release, when a Deploy URL is known. |

## Set up the secrets

To get every value below in one place, run `atc ci github --channel <name>`.
It prints the server and the org of your login, your role, and the path of
the org key file. It also prints the key id of that file, and whether
the server lists the key. Without `--channel`, it names the org's channels.

Then it prints the commands for steps 1 to 3 and the workflow file, with the
values filled in. It mints no key, runs no `gh` command, and prints no
secret. Add `--json` for a script.

1. Mint an operator key for CI. Use the role `org_operator`, or
   `org_hook_publisher` when the config declares hooks or a module. Do not use
   `org_admin`. An org admin mints it in Deploy: open **Access**, choose **Create API key**,
   and pick the role. `atc operator create` uses an admin API key when one is
   set (`ATC_ADMIN_TOKEN`, `--admin-token-file` or `--admin-token-stdin`).
   Otherwise it uses `ATC_SERVER_TOKEN` when that is set, and then your
   `atc auth login` session. To use your login, unset `ATC_SERVER_TOKEN`
   first. The login must be an org admin or a platform admin:

   ```bash
   atc operator create --name ci --key-label github-actions --role org_operator --org <org-id>
   # For hooks or a module:
   atc operator create --name ci --key-label github-actions --role org_hook_publisher --org <org-id>
   ```

   On your own server, add `--server <url>`.

2. Find the org signing key. It is the file that `atc org key generate` wrote:
   `~/.config/atc/org-keys/<org-id>.key`, or under `$ATC_CONFIG_HOME` or
   `$XDG_CONFIG_HOME/atc` when one is set. Register it with
   `atc org key register`. Devices trust only the keys that the org had when
   they enrolled, so use the key that the org already signs with.

3. In the repository, open Settings → Environments and create an environment
   such as `release`. Store the operator key as `ATC_TOKEN` and the contents of
   the key file as `ATC_SIGNING_KEY` in that environment, not as repository
   secrets.

4. Give the environment a deployment branch rule that allows only release tags,
   such as `v*`. For a production channel, also require a reviewer. Every
   signed release then needs one approval, and no other branch or pull request
   can read the signing key.

## Images for `oci` artifacts

An `oci` artifact in your config names its image with `source`, for example
`source "123456789012.dkr.ecr.us-west-2.amazonaws.com/app:latest"`. You do
not import that image yourself. When the atc cache of the runner does not
hold it, the action runs `atc oci import` for that image, then publishes
again. It does this once for each image.

- The runner needs read access to the registry. The import reads the
  credentials of the runner's Docker config, as `docker pull` does. For
  Amazon ECR, log in before the action:
  `aws ecr get-login-password | docker login --username AWS --password-stdin <registry>`.
- If the import fails, the step fails and names the image.
- The action imports an image only when the cache does not hold its tag. It
  does not check the registry for a newer image under a tag that is already
  cached. The cache is in the home directory of the runner user, so a
  self-hosted runner keeps it between jobs. On such a runner, a mutable tag
  such as `latest` keeps the image of its first import. Give each release a
  new tag or a digest (`app@sha256:…`), or run
  `atc oci import <source> --platform <platform>` before the action to refresh
  the tag. A hosted runner starts with an empty cache, so each run imports the
  current image.
- An `oci` artifact without `source` uses the image `<name>:latest` that a
  build on the same runner stored with `atc oci build`. The action does not
  build it.

## Signing is required for a release

The action never publishes an unsigned release. With `deliver: true`:

- An empty `signing-key` or `org` stops the run before anything uploads.
- If the server does not know the key, the run fails and names
  `atc org key register`. Re-run the job after you register the key. The re-run
  adopts the release that the failed run created.
- If the result reports `signed: false`, the step fails.
- If an earlier publish already published the same content under the same
  version label, `atc` reuses that release and does not sign it again. The
  action cannot prove that the earlier release is signed, so the step fails.
  Publish under a new version label. On a channel that requires signed
  releases, the server never reuses an unsigned release.

## How the action keeps the secrets out of the log

- Every input reaches the scripts through `env:`. No `${{ }}` expression is
  inlined in a `run:` script, so debug logging cannot print a secret.
- The token reaches `atc` as `ATC_SERVER_TOKEN`. The key reaches `atc` as a
  file, `$RUNNER_TEMP/atc-action-home/org-keys/<org>.key`, mode 0600. Neither
  is ever on a command line.
- The action removes a credential that the job sets for `atc`, such as
  `ATC_SERVER_TOKEN` or `ATC_CLIENT_SECRET`, from the environment of each
  step. With `token`, the publish call gets the `token` input as
  `ATC_SERVER_TOKEN`. No other program gets a credential.
- The action masks the token and the trimmed key, because GitHub masks only
  the exact secret string.
- `atc` runs with `ATC_CONFIG_HOME` set to that private directory. It does not
  read a login or a key that an earlier job left on a self-hosted runner.
- The action deletes the directory when the step exits, and a final
  `if: always()` step deletes it again.

Masking is not a security boundary. Anyone who can change a workflow that runs
in the environment can read its secrets. Protect `.github/workflows/` with
code-owner review, and pin this action by commit SHA.

## Sign a GitHub release

`templates/atc-release.yml` is a workflow for a release that a person makes on
the GitHub release page. The person uploads the release files there and
publishes the release. Then the workflow does these steps:

1. It downloads the files of the release.
2. It signs each file keyless through Sigstore. The signer is the workflow
   file at the release tag. No Sigstore signing key exists to store.
3. It copies the files into the bundle source of your `atc.kdl`. Then it runs
   this action with `deliver: true`, so atc signs the release with the org key.
4. It attaches a Sigstore bundle, `<file>.sigstore.json`, to the GitHub
   release for each file.

Devices verify the org-key signature. atcd does not verify the Sigstore bundle
yet. Until it does, a person can use the bundle to check where a file came
from:

```bash
cosign verify-blob app.tar --bundle app.tar.sigstore.json \
  --certificate-identity https://github.com/<owner>/<repo>/.github/workflows/atc-release.yml@refs/tags/v1.4.0 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

### Set up the release workflow

1. Copy `templates/atc-release.yml` into the `.github/workflows/` directory of
   your repository. Keep the file name, because the Sigstore signer is the
   workflow path.
2. Replace each value in angle brackets:
   - `<bundle-source-dir>`: the `source` of the bundle in `atc.kdl`, for
     example `deploy/app_bundle`. The release files go there.
   - `<commit-sha>`: the full 40-character commit SHA of this repository.
   - `<org-id>`, `<channel>` and `<install-url>`: the values that
     `atc ci github --channel <name>` prints.
3. Make the `release` environment and its two secrets, as in
   [Set up the secrets](#set-up-the-secrets). Give the environment a
   deployment rule that allows only release tags, such as `v*`.
4. For a production channel, require a reviewer on the environment. The
   reviewer then approves both signatures: the Sigstore signature and the
   org-key signature.

### How the workflow keeps the key safe

- The only trigger is a published release. A pull request from a fork cannot
  start it, and a draft release does not start it.
- The org key is a secret of the `release` environment. Only the atc step gets
  it, through the `signing-key` input. No `run:` script reads a secret.
- The job that holds the key can read the repository, but it cannot write it.
  A second job attaches the bundles. That job has the write token, but no
  secret and no OIDC token.
- Each action is pinned by a commit SHA. Pin this action the same way.
- The workflow does not run a release file. It only signs and copies it.

A person who can publish a release can start the workflow. So the environment
reviewer approves each release. Protect `.github/workflows/` with code-owner
review, as for the publish workflow.

### Private repositories

Sigstore can write a public record of each signature. Choose one of two
options for a private repository.

**Keyless signing with public Sigstore.** The template does this. It works on
every GitHub plan. Each signature makes a permanent entry in Rekor, the public
transparency log of Sigstore. The entry holds the certificate, so anyone can
read these values in it:

- the owner and the name of the repository, and its numeric ID;
- the path of the workflow file;
- the tag and the commit SHA.

The entry does not hold the file. If the names of your repository and your
tags must stay private, use the second option.

**GitHub artifact attestations.** For a private repository, GitHub signs
through its own Sigstore instance and writes no entry to the public Rekor.
This needs GitHub Enterprise Cloud. In the `publish` job, add the permission
`attestations: write`. Then replace the step that installs cosign and the step
that signs each file with these two steps:

```yaml
      - name: Attest the release files
        id: attest
        uses: actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8 # v4.2.2
        with:
          subject-path: ${{ runner.temp }}/release-files/*

      - name: Keep the attestation bundle
        env:
          BUNDLE: ${{ steps.attest.outputs.bundle-path }}
        run: |
          mkdir -p -- "$RUNNER_TEMP/sigstore-bundles"
          cp -- "$BUNDLE" "$RUNNER_TEMP/sigstore-bundles/attestation.sigstore.json"
```

One attestation then covers all files of the release. To check a file, run
`gh attestation verify <file> --repo <owner>/<repo>`. These signatures chain
to the trusted root of GitHub, not to the root of public Sigstore.
`gh attestation trusted-root` prints it.

## Mirror images into the atc registry

The `mirror` action copies container images from the registry that CI already
pushes to, for example Amazon ECR, into the registry of your atc-server. Your
registry stays the canonical copy. The atc copy is a deployment mirror: devices
and `atc ota publish --from-registry` read it. The action runs on GitHub
Actions only.

Each image is copied with `skopeo copy --preserve-digests`, so the mirror has
the same digest as the source. Use `runs-on: ubuntu-24.04` or later: its skopeo
has `--preserve-digests`, and the skopeo of ubuntu-22.04 does not. On another
runner, install a current skopeo and jq before the step.

```yaml
jobs:
  mirror:
    runs-on: ubuntu-24.04
    environment: release
    permissions:
      id-token: write
      contents: read
    steps:
      - uses: aws-actions/configure-aws-credentials@v6
        with:
          role-to-assume: ${{ vars.ECR_PULL_ROLE }}
          aws-region: us-east-1
      - uses: aws-actions/amazon-ecr-login@v2
      - uses: Agency-Tool-Company/atc-action/mirror@<40-character-sha>
        with:
          token: ${{ secrets.ATC_TOKEN }}
          server: atc.example.com
          namespace: acme
          platform: linux/amd64
          images: |
            123456789012.dkr.ecr.us-east-1.amazonaws.com/core/app:${{ github.ref_name }} core/app:${{ github.ref_name }}
```

The ECR login step writes the docker config that skopeo reads for the source.
The `token` is used only for the atc registry. The mirror never runs `atc`. So
it removes a credential that the job sets for `atc`, such as `ATC_SERVER_TOKEN`
or `ATC_CLIENT_SECRET`, from the environment of each program that it runs.

### Mirror inputs

| Input | Required | Description |
|---|---|---|
| `token` | yes | Operator API key of the org, role `org_operator` or higher. |
| `server` | yes | atc-server host or URL. An `http://` URL turns off TLS verification for the copy. |
| `namespace` | yes | The org's registry namespace, as Deploy's **Registry** page shows it. |
| `images` | yes | One image per line: `<source-ref> <repository>:<tag>`. The repository is the path below the namespace. `#` starts a comment. |
| `platform` | no | Copy only this platform of an image index, for example `linux/amd64`. Empty copies every platform. A source that is one image, not an index, is copied as it is, whatever its platform. |

The `images` output is a JSON array with one object per image: `source`,
`target` and `digest`.

### Mirror token scope

Today one operator API key gives write access to every repository in the org.
A key that can write only some repositories does not exist yet. Until it does,
store the key in an environment that only release tags can use, as in
[Set up the secrets](#set-up-the-secrets).

### Make a mirrored image installable

A mirrored image is not yet a version that a device installs. To make one,
mirror a single platform (`platform: linux/amd64`), then publish it:

```bash
atc ota publish --channel <channel> --from-registry core/app:v1.4.0 \
  --artifact app --version v1.4.0 --wait
```

## GitLab CI

`gitlab/atc-publish.yml` is a GitLab CI include. It holds every script it
runs, so one commit SHA pins all of it. GitLab fetches it without
authentication, so this repository must be public. While it is private,
commit the file to your project at a pinned commit and use `include: local:`
with the same `inputs`.

To get every value below in one place, run `atc ci gitlab --channel <name>`.

```yaml
# .gitlab-ci.yml
# `deploy` must be one of your stages. GitLab's default stages have it.

include:
  - remote: https://raw.githubusercontent.com/Agency-Tool-Company/atc-action/<commit-sha>/gitlab/atc-publish.yml
    inputs:
      stage: deploy
      channel: stable
      deliver: true
      org: <org-id>
      install-url: <install-url>
      server: <server-url>
```

`install-url` is the URL of the atc installer, as on GitHub. `server` is your
atc-server URL. Keep the line, unless the job sets `ATC_SERVER_URL`.

Use the full 40-character SHA. The job is named `atc-publish`. It runs on a
tag that starts with `v`, in the `release` environment. `stage` must be one
of the stages of your project.

The inputs are the GitHub inputs without `token` and `signing-key`, plus:

| Input | Default | Description |
|---|---|---|
| `stage` | `deploy` | Stage of the job. It must be in your `stages`. |
| `environment` | `release` | Environment of the job. Scope the variables to it. |
| `image` | `debian:bookworm-slim` | Job image. It needs `bash`. As root on an image with `apt-get` or `apk`, the job installs `curl`, `jq`, CA certificates and OpenSSL 3 when they are missing. The image's package repositories must have OpenSSL 3 (Debian 12, Ubuntu 22.04, Alpine 3.17 or later). |

The token and the key are CI/CD variables, never inputs. GitLab writes inputs
into the expanded configuration, which the pipeline editor shows. In Settings
→ CI/CD → Variables, add `ATC_TOKEN` (the operator key) and `ATC_SIGNING_KEY`
(the contents of the key file). Select **Protect variable** and **Mask
variable**, and set the environment scope to `release`.

Store each value as one line with no spaces. The job refuses a value with
whitespace, because GitLab masks only the stored string. Protect your release
tags (Settings → Repository → Protected tags): a protected variable reaches
only jobs on a protected branch or tag.

GitLab has no tag-only rule for variables. A job on a protected branch, such
as the default branch, also gets the variables when its environment is
`release`. So give no other job that environment. On a Premium or Ultimate
plan, also protect it (Settings → CI/CD → Protected environments), with an
approval for a production channel.

To change `rules`, `needs` or `tags`, define a job named `atc-publish` in your
own file. GitLab merges it over the included job and replaces those lists.
Do not widen `rules` to a branch: the job would sign from that branch. Do not
set `script` or `after_script`. GitLab replaces them instead of appending.
`script` is the publish, and `after_script` removes the key directory of a
killed job.

A later job reads the result from the job's dotenv report:

| Variable | Value |
|---|---|
| `ATC_PUBLISH_DELIVERY_ID` | The release that the run created or reused. Empty without `deliver`. |
| `ATC_PUBLISH_VERSION` | The published version label. |
| `ATC_PUBLISH_SIGNED` | `true` when this run signed the release. Empty without `deliver`. |
| `ATC_PUBLISH_CONSOLE_URL` | Deploy link to the release, when a Deploy URL is known. |

A job that sets `dependencies: []`, or `needs` with `artifacts: false`, does
not get them. The summary table is in the job log. An error is a line that
starts with `error:`.

On a shell executor, the key directory is `$TMPDIR/atc-action-<job id>`
(default `/tmp`), mode 0700. The job removes it when it exits, and
`after_script` removes it, and the job's script directory, after a job that
was killed.

## Bitbucket Pipelines

A Bitbucket step runs `scripts/run.sh bitbucket` from a copy of this
repository at one commit.

To get every value below in one place, run `atc ci bitbucket --channel <name>`.

```yaml
# bitbucket-pipelines.yml
pipelines:
  tags:
    "v*":
      - step:
          name: atc publish
          image: atlassian/default-image:4
          deployment: production
          script:
            - export ATC_ACTION_REF=<commit-sha>
            - rm -rf /tmp/atc-action && mkdir -p /tmp/atc-action
            - env -u ATC_TOKEN -u ATC_SIGNING_KEY curl -fsSL --retry 3 --retry-delay 2 "https://github.com/Agency-Tool-Company/atc-action/archive/$ATC_ACTION_REF.tar.gz" | env -u ATC_TOKEN -u ATC_SIGNING_KEY tar -xz --strip-components=1 -C /tmp/atc-action
            - export ATC_ACTION_CHANNEL=stable ATC_ACTION_DELIVER=true ATC_ACTION_ORG=<org-id> ATC_ACTION_INSTALL_URL=<install-url> ATC_ACTION_SERVER=<server-url>
            - bash /tmp/atc-action/scripts/run.sh bitbucket
          after-script:
            - rm -rf "${TMPDIR:-/tmp}/atc-action-$(printf '%s' "$BITBUCKET_STEP_UUID" | tr -cd 'A-Za-z0-9_-')"
          artifacts:
            - atc-publish.env
```

`ATC_ACTION_INSTALL_URL` is the URL of the atc installer, as on GitHub.
`ATC_ACTION_SERVER` is your atc-server URL. Keep it, unless the step sets
`ATC_SERVER_URL`.

Use the full 40-character SHA. The step downloads the archive without
authentication, so the archive URL works only while this repository is
public. While it is private, GitHub returns 404. Then commit the `scripts/`
directory of this repository at a pinned commit to your project, for example
as `.atc-action/scripts/`. Remove the first three lines of `script`, and
replace its last line with this line, which downloads nothing:

```yaml
            - bash .atc-action/scripts/run.sh bitbucket
```

The image needs `bash`, `curl`, `tar` and CA certificates, because the
step's own lines use them. As root on an image with `apt-get` or `apk`, the
step installs `jq` and OpenSSL 3 when they are missing. OpenSSL 3 checks the
signature of the atc installer. The image's package repositories must have
OpenSSL 3 (Debian 12, Ubuntu 22.04, Alpine 3.17 or later).

`env -u` keeps the secured variables out of `curl` and `tar`. The
`after-script` removes the key directory after a self-hosted runner kills the
step, because a kill skips the cleanup of `run.sh`. It keeps only letters,
digits, `_` and `-` of the step UUID, as `run.sh` does. The line that
removes `/tmp/atc-action` clears a tree that an earlier step left on a
persistent runner.

The inputs are the GitHub inputs without `token` and `signing-key`, as
variables that the step exports:

| Variable | Input |
|---|---|
| `ATC_ACTION_CHANNEL`, `ATC_ACTION_VERSION`, `ATC_ACTION_DELIVER`, `ATC_ACTION_ORG`, `ATC_ACTION_INSTALL_URL`, `ATC_ACTION_SERVER`, `ATC_ACTION_CONSOLE_URL`, `ATC_ACTION_CONFIG`, `ATC_ACTION_ONLY`, `ATC_ACTION_WAIT` | The GitHub input of the same name, in lower case with `-` for `_`. |
| `ATC_ACTION_TRACK` | `atc-track`. |

`ATC_ACTION_VERSION` defaults to `BITBUCKET_TAG`, else `BITBUCKET_BRANCH`.

The token and the key are secured deployment variables, never exported in
the step. In Repository settings → Pipelines → Deployments, open the
environment that `deployment:` names. Add `ATC_TOKEN` (the operator key) and
`ATC_SIGNING_KEY` (the contents of the key file), and select **Secured**.
Store each value as one line with no spaces. The step refuses a value with
whitespace, because Bitbucket masks only the stored string.

Outside a deployment stage, a pipeline can use each environment in one step
only, so give no other step this one. Bitbucket lets any pipeline deploy to an
environment until you set deployment permissions, which need a Premium plan.
A branch list that holds only `main` does not match this tag step, so the
step cannot deploy. If your plan accepts patterns in the list, allow `v*`. A
permission for users or groups can pause the automatic tag run until an
allowed user resumes it.

The step writes the four `ATC_PUBLISH_` variables of the GitLab table to
`atc-publish.env` in `BITBUCKET_CLONE_DIR`, because Bitbucket collects
artifacts only from there. A later step reads them with
`source atc-publish.env`. The summary table is in the step log. An error is
a line that starts with `error:`. An input error names the variable to
set.

On a self-hosted runner, the key directory is
`$TMPDIR/atc-action-<step uuid>` (default `/tmp`), mode 0700. The step
removes it when it exits, and the `after-script` removes it after a kill.

## Development

We build the action in our own source tree and publish each change here as
one commit. Each publish replaces the whole tree, so we can't merge pull
requests here. Found a bug or stuck on setup? Open an issue.

The scripts are:

- `scripts/install-atc.sh` checks the signature of the atc installer, then
  runs it to install the atc CLI.
- `scripts/publish.sh` lints and publishes.
- `scripts/run.sh <platform>` is the entry point on GitLab CI and Bitbucket
  Pipelines. It maps the platform's variables, checks for curl, jq, CA
  certificates and OpenSSL 3, and runs the other two scripts. GitHub does
  not use it.
- `scripts/platform.sh` loads the platform adapter,
  `scripts/platform-<name>.sh`. The adapter holds all the code that differs
  per platform: how the scripts report errors, outputs and the summary, and
  the names of the inputs. `scripts/dotenv-adapter.sh` holds the part that
  the GitLab and Bitbucket adapters share.
- `gitlab/atc-publish.yml` is a generated file. It holds the job and a copy
  of each script that the job runs. Do not edit it.

## License

Copyright 2026 Agency Tool Company. Licensed under the Apache License, Version
2.0. See [LICENSE](LICENSE).
