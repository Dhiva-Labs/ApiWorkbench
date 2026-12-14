# apiworkbench-cli in CI

`apiworkbench-cli` runs an ApiWorkbench workspace export or a Postman
collection without the app and exits 0 when everything passed, 1 when a
request or check failed and 2 for a wrong argument. Reports: `-r cli,json,junit,html`.
It ships on its own in three forms, each built from the same release.

| Form | Where | For |
|---|---|---|
| GitHub Action | [`Dhiva-Labs/apiworkbench-action`](https://github.com/Dhiva-Labs/apiworkbench-action) | GitHub Actions: installs, verifies, runs, writes the job summary |
| Container image | `ghcr.io/dhiva-labs/apiworkbench-cli` (amd64, arm64) | GitLab CI, Jenkins, Azure Pipelines, CircleCI, `docker run` anywhere |
| Archive | [Releases](https://github.com/Dhiva-Labs/ApiWorkbench/releases): `apiworkbench-cli-<version>-<os>-<arch>` | any other runner, or a laptop |

## Archives

| File | Platform |
|---|---|
| `apiworkbench-cli-<version>-linux-x64.tar.gz` | Linux x64 (glibc) |
| `apiworkbench-cli-<version>-linux-arm64.tar.gz` | Linux arm64 (glibc) |
| `apiworkbench-cli-<version>-windows-x64.zip` | Windows x64 |
| `apiworkbench-cli-<version>-windows-arm64.zip` | Windows arm64 |

Each archive holds one folder with `bin/apiworkbench-cli` (`.exe` on Windows),
`lib/` (a native library the program loads from `../lib`), `LICENSE` and
`README.txt`. Keep `bin/` and `lib/` together; the folder can be anywhere.
Each archive has a `.sha256` file, and `SHA256SUMS` lists all four.
There is no macOS build.

```sh
VERSION=1.6.0
curl -fsSLO "https://github.com/Dhiva-Labs/ApiWorkbench/releases/download/v$VERSION/apiworkbench-cli-$VERSION-linux-x64.tar.gz"
curl -fsSLO "https://github.com/Dhiva-Labs/ApiWorkbench/releases/download/v$VERSION/apiworkbench-cli-$VERSION-linux-x64.tar.gz.sha256"
sha256sum -c "apiworkbench-cli-$VERSION-linux-x64.tar.gz.sha256"
tar -xzf "apiworkbench-cli-$VERSION-linux-x64.tar.gz"
export PATH="$PWD/apiworkbench-cli-$VERSION-linux-x64/bin:$PATH"
apiworkbench-cli --version
```

## Container image

Tags: `<version>` (for example `1.6.0`), `<major>.<minor>` (`1.6`) and
`latest`. Pin `<major>.<minor>` for patch updates, or `<version>` for exact
builds. The image is `debian:stable-slim` with CA certificates, runs as the
non-root user `runner` (uid 10001), has `/work` as its working directory and
`apiworkbench-cli` as its entrypoint.

```sh
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/work" \
  ghcr.io/dhiva-labs/apiworkbench-cli:1.6 \
  run collection.json -e env.json -r cli,junit --reporter-junit-export results/junit.xml
```

`--user` makes the reports yours instead of uid 10001's. Systems that start a
shell in the image to run script steps (GitLab CI, Jenkins) need the
entrypoint cleared; the templates below do that.

## Templates

Copy one, replace the `<placeholders>`, and keep secrets in the CI's secret
store, never in the file. All of them write a JUnit report that the CI shows
in its test tab.

| CI | File |
|---|---|
| GitHub Actions, with the Action or with Docker | [github-actions.md](github-actions.md) |
| GitLab CI | [gitlab-ci.md](gitlab-ci.md) |
| Jenkins (declarative pipeline) | [jenkins.md](jenkins.md) |
| Azure Pipelines | [azure-pipelines.md](azure-pipelines.md) |
| CircleCI | [circleci.md](circleci.md) |

## Secrets

Collections read secrets from variables. Write them into an environment file
at run time from the CI's secret store instead of committing them:

```sh
jq -n --arg token "$API_TOKEN" '{name:"ci",values:[{key:"token",value:$token}]}' > ci-env.json
apiworkbench-cli run collection.json -e ci-env.json
```

or pass single values with `--env-var token="$API_TOKEN"` (visible to other
processes of the same machine while the run lasts, which a shared runner may
not want).
Mask the secret in the CI's own settings so it stays out of logs.
