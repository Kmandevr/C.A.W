# caw-server (the dedicated server, docs/server.md) built from source as a small container image: the Dart SDK
# compiles it, and the runtime image holds only the executables and the few system files they need. Build from
# app/packages, which holds caw_collab and the caw_services package it uses:
#   docker build -f app/packages/caw_collab/Dockerfile -t caw-server app/packages
# Releases publish ghcr.io/kmandevr/caw-server, made from the release's own binaries by Dockerfile.release.
# Run it with a volume for /data and the port published; the pairing code is in the container's log:
#   docker run -d --name caw-server -v caw-server-data:/data -p 7420:7420 caw-server
#   docker logs caw-server
#
# Assumption (Docker Hub, checked 2026-12-03; re-check on each bump): the official dart:3.13.5 image is the Dart
# that Flutter 3.47.7 in .github/workflows/app.yml bundles, and its /runtime/ holds what an AOT executable needs
# on an empty (scratch) image.
FROM dart:3.13.5@sha256:8604cbd137b6d67c24f49b916f2aa9b67d71b539576e0178bf161d831c9e344f AS build
WORKDIR /src
COPY caw_services/ caw_services/
COPY caw_collab/ caw_collab/
WORKDIR /src/caw_collab
# --enforce-lockfile: exactly the packages in the committed pubspec.lock, or the build fails.
RUN dart pub get --enforce-lockfile \
    && mkdir -p /out/data \
    && dart compile exe bin/caw_server.dart -o /out/caw-server \
    && dart compile exe bin/caw_mcp.dart -o /out/caw-mcp \
    && /out/caw-server --version

FROM scratch
COPY --from=build /runtime/ /
COPY --from=build /out/caw-server /out/caw-mcp /app/
COPY --from=build --chown=65532:65532 /out/data /data
# An unprivileged user: the server needs no root.
USER 65532:65532
VOLUME /data
EXPOSE 7420
ENTRYPOINT ["/app/caw-server"]
# IPv4 inside the container: Docker publishes ports over IPv4 by default, and a container without IPv6 cannot
# listen on "::". Port mapping from inside Docker's own network reaches Docker, not the router: forward the port on
# the router, or run with --network host to let the server map it.
CMD ["--data", "/data", "--bind", "0.0.0.0"]
