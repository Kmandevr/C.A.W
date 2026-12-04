# The standalone session host (caw_host) as a small container image: the Dart SDK compiles it, and the runtime
# image holds only the executable and the few system files it needs. Build from app/packages, which holds
# caw_collab and the caw_services package it uses:
#   docker build -f app/packages/caw_collab/Dockerfile -t caw-host app/packages
# Run it with a config at /config/host.json (secrets in files beside it) and a volume for /data.
#
# Assumption (Docker Hub, checked 2026-12-03; re-check on each bump): the official dart:3.13.5 image is the Dart
# that Flutter 3.47.7 in .github/workflows/app.yml bundles, and its /runtime/ holds what an AOT executable needs
# on an empty (scratch) image.
FROM dart:3.13.5 AS build
WORKDIR /src
COPY caw_services/ caw_services/
COPY caw_collab/ caw_collab/
WORKDIR /src/caw_collab
# --enforce-lockfile: exactly the packages in the committed pubspec.lock, or the build fails.
RUN dart pub get --enforce-lockfile \
    && mkdir -p /out/data \
    && dart compile exe bin/caw_host.dart -o /out/caw_host \
    && /out/caw_host --version

FROM scratch
COPY --from=build /runtime/ /
COPY --from=build /out/caw_host /app/caw_host
COPY --from=build --chown=65532:65532 /out/data /data
# An unprivileged user: the host needs no root.
USER 65532:65532
VOLUME /data
EXPOSE 7420
ENTRYPOINT ["/app/caw_host"]
CMD ["--config", "/config/host.json", "--data-dir", "/data", "--bind", "0.0.0.0"]
