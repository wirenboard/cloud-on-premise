ARG TIMESCALE_IMAGE=timescale/timescaledb-ha:pg17.11-ts2.30.2

FROM ${TIMESCALE_IMAGE} AS build

USER root
WORKDIR /build

RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc libc6-dev make \
    && major=$(pg_config --version | sed -E 's/^PostgreSQL ([0-9]+).*/\1/') \
    && apt-get download "postgresql-server-dev-$major=$(dpkg-query -W -f='${Version}' "postgresql-$major")" \
    && dpkg -x postgresql-server-dev-*.deb /

COPY guard/Makefile guard/wb_explain_guard.c ./

RUN make with_llvm=no

FROM ${TIMESCALE_IMAGE}

LABEL org.opencontainers.image.source="https://github.com/wirenboard/cloud-on-premise"
LABEL org.opencontainers.image.description="TimescaleDB for Wiren Board Cloud on-premise: the metrics schema and the EXPLAIN guard"

COPY --from=build /build/wb_explain_guard.so /usr/lib/postgresql/17/lib/
COPY guard/LICENSE /usr/share/doc/wb_explain_guard/LICENSE
COPY init.sql.tmpl apply-init.sh /timescale/
COPY apply-init.sh /docker-entrypoint-initdb.d/10-apply-init.sh

# The first two libraries are the image's; the guard sees only server-logged messages.
CMD ["postgres", "-c", "shared_preload_libraries=timescaledb,pg_textsearch,wb_explain_guard", "-c", "log_min_messages=warning"]
