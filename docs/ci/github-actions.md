# GitHub Actions

## With the Action

[`Dhiva-Labs/apiworkbench-action`](https://github.com/Dhiva-Labs/apiworkbench-action)
installs the right archive for the runner (Linux or Windows, x64 or arm64),
checks its sha256, caches it, runs the collection and writes a job summary.
Its README lists every input and output.

`.github/workflows/api-tests.yml`:

```yaml
name: API tests

on:
  push:
    branches: [main]
  pull_request:
  schedule:
    - cron: '17 5 * * *'   # every day, to catch an API that broke on its own

permissions:
  contents: read
  checks: write            # for the test report

jobs:
  api-tests:
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        environment: [staging]       # add dev, prod, ...
    steps:
      - uses: actions/checkout@v7

      # Secrets: write them into an environment file, never into `args`.
      - name: Write the environment file
        env:
          API_TOKEN: ${{ secrets.API_TOKEN }}
        run: |
          jq -n --arg t "$API_TOKEN" '{name:"ci",values:[{key:"token",value:$t}]}' > "$RUNNER_TEMP/secrets-env.json"

      - uses: Dhiva-Labs/apiworkbench-action@v1
        with:
          collection: api/<collection>.json
          environment: api/${{ matrix.environment }}.json
          globals: ${{ runner.temp }}/secrets-env.json
          reporters: cli,junit,html
          report-directory: reports-${{ matrix.environment }}
          version: <1.6.0>

      - uses: mikepenz/action-junit-report@v6
        if: always()
        with:
          report_paths: reports-${{ matrix.environment }}/report.xml

      - uses: actions/upload-artifact@v7
        if: always()
        with:
          name: api-reports-${{ matrix.environment }}
          path: reports-${{ matrix.environment }}
```

## Without the Action, with Docker

Same result with the container image on a Linux runner; runs on any runner that has Docker.

```yaml
name: API tests

on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read
  checks: write

jobs:
  api-tests:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7

      - name: Run the collection
        env:
          API_TOKEN: ${{ secrets.API_TOKEN }}
        run: |
          mkdir -p reports
          jq -n --arg t "$API_TOKEN" '{name:"ci",values:[{key:"token",value:$t}]}' > "$RUNNER_TEMP/secrets-env.json"
          docker run --rm --user "$(id -u):$(id -g)" \
            -v "$PWD:/work" -v "$RUNNER_TEMP/secrets-env.json:/secrets-env.json:ro" \
            ghcr.io/dhiva-labs/apiworkbench-cli:<1.6> \
            run api/<collection>.json -e api/<staging>.json -g /secrets-env.json \
            -r cli,junit --reporter-junit-export reports/junit.xml

      - uses: mikepenz/action-junit-report@v6
        if: always()
        with:
          report_paths: reports/junit.xml
```

A collection that calls a server on the runner itself needs `--network host`
in the `docker run`.

## Without the Action or Docker, with the archive

```yaml
      - name: Install apiworkbench-cli
        env:
          VERSION: <1.6.0>
        run: |
          base="https://github.com/Dhiva-Labs/ApiWorkbench/releases/download/v$VERSION"
          name="apiworkbench-cli-$VERSION-linux-x64.tar.gz"
          curl -fsSLO "$base/$name"
          curl -fsSLO "$base/$name.sha256"
          sha256sum -c "$name.sha256"
          tar -xzf "$name"
          echo "$PWD/apiworkbench-cli-$VERSION-linux-x64/bin" >> "$GITHUB_PATH"
      - run: apiworkbench-cli run api/<collection>.json -e api/<staging>.json -r cli,junit --reporter-junit-export reports/junit.xml
```

## Job summary

`-r summary` writes a Markdown summary (totals, failed checks with their
request names and messages, duration) to the file `GITHUB_STEP_SUMMARY`
names, which GitHub shows on the run page. With the archive:

```yaml
      - run: apiworkbench-cli run api/<collection>.json -e api/<staging>.json -r cli,junit,summary --reporter-junit-export reports/junit.xml
```

With Docker, pass the file in (`-e GITHUB_STEP_SUMMARY -v "$GITHUB_STEP_SUMMARY:$GITHUB_STEP_SUMMARY"`
before the image name). Elsewhere, or to keep the file, use
`--reporter-summary-export summary.md`. Secret variable values are masked in
the summary like in every report.
