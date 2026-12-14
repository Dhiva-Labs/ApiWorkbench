# Jenkins

Declarative pipeline (`Jenkinsfile`) that runs in the container image on an
agent with Docker. `--entrypoint=` clears the image's entrypoint, which Jenkins
needs to keep the container alive and run `sh` steps in it. The JUnit report is
published even when the run fails (`post { always }`).

```groovy
pipeline {
  agent {
    docker {
      image 'ghcr.io/dhiva-labs/apiworkbench-cli:<1.6>'
      args '--entrypoint='
    }
  }

  options {
    timeout(time: 15, unit: 'MINUTES')
    timestamps()
  }

  stages {
    stage('API tests') {
      steps {
        // 'api-token' is a "Secret text" credential in Jenkins.
        withCredentials([string(credentialsId: 'api-token', variable: 'API_TOKEN')]) {
          sh '''
            mkdir -p reports
            apiworkbench-cli run api/<collection>.json \
              -e api/<staging>.json \
              --env-var "token=$API_TOKEN" \
              -r cli,junit,html \
              --reporter-junit-export reports/junit.xml \
              --reporter-html-export reports/report.html
          '''
        }
      }
    }
  }

  post {
    always {
      junit testResults: 'reports/junit.xml', allowEmptyResults: false
      archiveArtifacts artifacts: 'reports/**', allowEmptyArchive: true
    }
  }
}
```

The single quotes around the `sh` script keep Groovy from expanding
`$API_TOKEN`; the shell does, and Jenkins masks the value in the log.
