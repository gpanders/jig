FROM debian:trixie-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        extrepo ca-certificates libatomic1 python3-minimal llvm git curl xz-utils \
    && extrepo enable mise \
    && apt-get update \
    && apt-get install -y --no-install-recommends mise \
    && rm -rf /var/lib/apt/lists/*
