# Azure Pipelines

`azure-pipelines.yml`. It calls `docker run` on a Microsoft-hosted Ubuntu
agent instead of using a container job, because container jobs need Node.js
inside the image. `PublishTestResults@2` fills the Tests tab.

```yaml
trigger:
  branches:
    include: [main]
pr:
  branches:
    include: ['*']

pool:
  vmImage: ubuntu-latest

variables:
  - name: image
    value: ghcr.io/dhiva-labs/apiworkbench-cli:<1.6>

steps:
  - checkout: self

  - script: |
      mkdir -p reports
      docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/work" \
        -e API_TOKEN \
        --entrypoint sh "$IMAGE" -c '
          apiworkbench-cli run api/<collection>.json \
            -e api/<staging>.json \
            --env-var "token=$API_TOKEN" \
            -r cli,junit,html \
            --reporter-junit-export reports/junit.xml \
            --reporter-html-export reports/report.html'
    displayName: Run the collection
    env:
      IMAGE: $(image)
      # API_TOKEN is a secret variable (Pipelines > Edit > Variables, "Keep this
      # value secret"); secrets are not passed to scripts unless mapped here.
      API_TOKEN: $(API_TOKEN)

  - task: PublishTestResults@2
    displayName: Publish the test results
    condition: succeededOrFailed()
    inputs:
      testResultsFormat: JUnit
      testResultsFiles: reports/junit.xml
      testRunTitle: API tests
      failTaskOnFailedTests: false

  - publish: reports
    artifact: api-reports
    condition: succeededOrFailed()
```

The `docker run` step fails the job when a check fails (exit code 1), so
`failTaskOnFailedTests` can stay `false`.
