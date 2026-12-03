ARG PI_VERSION

FROM node:22-bullseye-slim AS build
ARG PI_VERSION
ARG MOUNT_PATH=/opt/pi
RUN apt-get update && apt-get install -y --no-install-recommends patchelf && rm -rf /var/lib/apt/lists/*
RUN test -n "${PI_VERSION}" && \
    (npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}" || \
     npm install -g --ignore-scripts "@mariozechner/pi-coding-agent@${PI_VERSION}")
RUN set -eux; \
    mkdir -p /out/bin /out/lib; \
    cp -R /usr/local/lib/node_modules /out/lib/node_modules; \
    cp /usr/local/bin/node /out/bin/node; \
    for library in libstdc++.so.6 libgcc_s.so.1; do \
        found="$(find /lib /usr/lib -name "$library" | head -1)"; \
        if [ -n "$found" ]; then cp -L "$found" /out/lib/; fi; \
    done; \
    patchelf --force-rpath --set-rpath "${MOUNT_PATH}/lib" /out/bin/node; \
    entry="$(node -e 'const fs = require("fs"); const path = require("path"); const root = "/usr/local/lib/node_modules"; for (const name of ["@earendil-works/pi-coding-agent", "@mariozechner/pi-coding-agent"]) { const file = path.join(root, name, "package.json"); if (!fs.existsSync(file)) continue; const pkg = JSON.parse(fs.readFileSync(file, "utf8")); const bin = typeof pkg.bin === "string" ? pkg.bin : pkg.bin.pi; process.stdout.write(path.posix.join(name, bin.replace(/^\.\//, ""))); process.exit(0); } process.exit(1);')"; \
    printf '#!/bin/sh\nexec "%s/bin/node" "%s/lib/node_modules/%s" "$@"\n' "${MOUNT_PATH}" "${MOUNT_PATH}" "$entry" > /out/bin/pi; \
    chmod 755 /out/bin/pi

FROM scratch
COPY --from=build /out/bin/ /bin/
COPY --from=build /out/lib/ /lib/
