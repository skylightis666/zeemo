FROM ubuntu:24.04 AS build
ARG ZIG_VERSION=0.16.0
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    ZIG_ARCH="$(uname -m)"; \
    case "${ZIG_ARCH}" in \
        x86_64|aarch64) ;; \
        *) echo "unsupported arch: ${ZIG_ARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}.tar.xz" | tar -xJ -C /opt; \
    mv "/opt/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}" /opt/zig
ENV PATH="/opt/zig:${PATH}"

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
COPY examples ./examples
RUN set -eu; \
    zig build -Dtarget="$(uname -m)-linux-musl" --release=fast

FROM scratch
COPY --from=build /src/zig-out/bin/fhir-patient /fhir-patient
EXPOSE 8080
ENTRYPOINT ["/fhir-patient"]
