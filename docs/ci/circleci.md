# CircleCI

`.circleci/config.yml`. It uses the `machine` executor and `docker run`: the
Docker executor's `checkout` step needs `git` inside the image, and this one
holds only the runner. `store_test_results` fills the Tests tab.

```yaml
version: 2.1

jobs:
  api-tests:
    machine:
      image: ubuntu-2404:current
    steps:
      - checkout
      - run:
          name: Run the collection
          command: |
            mkdir -p reports
            # API_TOKEN is a project environment variable or a context secret.
            docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/work" \
              -e API_TOKEN --entrypoint sh \
              ghcr.io/dhiva-labs/apiworkbench-cli:<1.6> -c '
                apiworkbench-cli run api/<collection>.json \
                  -e api/<staging>.json \
                  --env-var "token=$API_TOKEN" \
                  -r cli,junit,html \
                  --reporter-junit-export reports/junit.xml \
                  --reporter-html-export reports/report.html'
      - store_test_results:
          path: reports
      - store_artifacts:
          path: reports

workflows:
  api-tests:
    jobs:
      - api-tests:
          context: <your-context>
```
