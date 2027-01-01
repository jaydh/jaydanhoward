# Security-audit CronJob image (homelab service/security-audit.yaml): the
# Rust reporter in security-audit/src plus cargo-audit. Only needs amd64 —
# the CronJob pins nodeSelector kubernetes.io/arch: amd64.

FROM docker.io/library/rust:1-bookworm AS builder
RUN cargo install cargo-audit --locked
WORKDIR /src
COPY security-audit/Cargo.toml security-audit/Cargo.lock ./
COPY security-audit/src ./src
RUN cargo build --release --locked

FROM docker.io/library/debian:bookworm-slim
# cargo-audit clones the advisory DB over HTTPS.
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ca-certificates libssl3 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=builder /usr/local/cargo/bin/cargo-audit /app/cargo-audit
COPY --from=builder /src/target/release/security-audit /app/security-audit
ENTRYPOINT ["/app/security-audit"]
