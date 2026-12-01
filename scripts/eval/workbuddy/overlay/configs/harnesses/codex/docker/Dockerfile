ARG CODEX_VERSION

FROM node:22-bookworm-slim AS build
ARG CODEX_VERSION
ARG MOUNT_PATH=/opt/codex
RUN test -n "${CODEX_VERSION}" && \
    npm install -g "@openai/codex@${CODEX_VERSION}"
RUN set -eux; \
    vendor="$(find /usr/local/lib/node_modules -type d -name x86_64-unknown-linux-musl -path '*/vendor/*' | head -1)"; \
    test -n "$vendor"; \
    mkdir -p /out/bin /out/lib; \
    cp -R "$vendor" /out/lib/codex; \
    binary="$(cd /out/lib/codex && find . -type f -name codex -perm -u+x ! -path './codex-resources/*' | head -1)"; \
    test -n "$binary"; \
    rg="$(cd /out/lib/codex && find . -type f -name rg -perm -u+x | head -1)"; \
    rg_dir="$(dirname "${rg:-./codex-path/rg}")"; \
    printf '#!/bin/sh\nPATH="%s/lib/codex/%s:$PATH"\nexport PATH\nexec "%s/lib/codex/%s" "$@"\n' \
        "${MOUNT_PATH}" "${rg_dir#./}" "${MOUNT_PATH}" "${binary#./}" > /out/bin/codex; \
    chmod 755 /out/bin/codex

FROM scratch
COPY --from=build /out/bin/ /bin/
COPY --from=build /out/lib/ /lib/
