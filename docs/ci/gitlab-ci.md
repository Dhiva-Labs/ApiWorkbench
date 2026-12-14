# GitLab CI

`.gitlab-ci.yml`. The image's entrypoint is cleared (`entrypoint: [""]`) so
GitLab can run the `script` lines in a shell. The JUnit file shows up in the
merge request's test tab, and the whole `reports/` folder is kept as an
artifact even when the job fails.

```yaml
api-tests:
  stage: test
  image:
    name: ghcr.io/dhiva-labs/apiworkbench-cli:<1.6>
    entrypoint: [""]
  variables:
    API_BASE_URL: <https://staging.example.com>
  script:
    - mkdir -p reports
    # API_TOKEN is a masked CI/CD variable (Settings > CI/CD > Variables).
    - >
      apiworkbench-cli run api/<collection>.json
      -e api/<staging>.json
      --env-var "token=$API_TOKEN"
      --env-var "base=$API_BASE_URL"
      -r cli,junit,html
      --reporter-junit-export reports/junit.xml
      --reporter-html-export reports/report.html
  artifacts:
    when: always
    expire_in: 1 week
    paths:
      - reports/
    reports:
      junit: reports/junit.xml
  rules:
    - if: $CI_PIPELINE_SOURCE == "merge_request_event"
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
```

On GitLab runners without Docker, install the Linux archive in `before_script`
the way [README.md](README.md#archives) shows.
