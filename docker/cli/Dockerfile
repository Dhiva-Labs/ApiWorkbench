# apiworkbench-cli, the ApiWorkbench command-line runner, as a container image.
#
# No Flutter or Dart in here: the image is made from the standalone Linux
# archives that tool/package_cli.sh writes, so it holds exactly what the
# release attaches. The build context is a folder with
#   apiworkbench-cli-<VERSION>-linux-x64.tar.gz     (+ .sha256)
#   apiworkbench-cli-<VERSION>-linux-arm64.tar.gz   (+ .sha256)
# and this file is given with -f:
#
#   docker buildx build -f docker/cli/Dockerfile --build-arg VERSION=1.6.0 \
#     --platform linux/amd64,linux/arm64 -t apiworkbench-cli dist-cli
#
# The program needs glibc only (libc, libm, libdl, libpthread), so the slim
# Debian base is enough. It is Debian rather than distroless because GitLab CI
# and Jenkins start a shell in the image to run their script steps.

FROM debian:stable-slim AS unpack
ARG TARGETARCH
ARG VERSION
WORKDIR /unpack
COPY apiworkbench-cli-${VERSION}-linux-*.tar.gz* ./
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) arch=x64 ;; \
      arm64) arch=arm64 ;; \
      *) echo "unsupported TARGETARCH '$TARGETARCH'" >&2; exit 1 ;; \
    esac; \
    name="apiworkbench-cli-${VERSION}-linux-${arch}"; \
    sha256sum -c "$name.tar.gz.sha256"; \
    tar -xzf "$name.tar.gz"; \
    mv "$name" /opt/apiworkbench-cli

FROM debian:stable-slim
ARG VERSION
ARG REVISION=unknown
LABEL org.opencontainers.image.title="apiworkbench-cli" \
      org.opencontainers.image.description="Command-line runner for ApiWorkbench and Postman collections, for CI" \
      org.opencontainers.image.source="https://github.com/Dhiva-Labs/ApiWorkbench" \
      org.opencontainers.image.url="https://github.com/Dhiva-Labs/ApiWorkbench" \
      org.opencontainers.image.documentation="https://github.com/Dhiva-Labs/ApiWorkbench/tree/main/docs/ci" \
      org.opencontainers.image.vendor="Dhiva Labs" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}"

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --uid 10001 --create-home --shell /usr/sbin/nologin runner \
 && mkdir /work \
 && chown runner:runner /work

COPY --from=unpack /opt/apiworkbench-cli /opt/apiworkbench-cli
ENV PATH="/opt/apiworkbench-cli/bin:${PATH}"

USER runner
WORKDIR /work
ENTRYPOINT ["apiworkbench-cli"]
CMD ["--help"]
