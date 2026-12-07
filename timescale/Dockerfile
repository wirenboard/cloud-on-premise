ARG TIMESCALE_IMAGE=timescale/timescaledb-ha:pg17.11-ts2.30.2

FROM ${TIMESCALE_IMAGE} AS timescale

ARG PG_MAJOR=17
# On-premise 2.0.x volumes carry this version; the update script from it must stay in the image.
ARG TIMESCALE_FROM=2.21.3

USER root
RUN set -eu; \
    lib="/usr/lib/postgresql/${PG_MAJOR}/lib"; \
    ext="/usr/share/postgresql/${PG_MAJOR}/extension"; \
    cur="$(sed -nE "s/^default_version = '(.*)'/\1/p" "$ext/timescaledb.control")"; \
    mkdir -p /out/lib /out/ext; \
    cp "$lib/timescaledb.so" "$lib/timescaledb-$cur.so" "$lib/timescaledb-tsl-$cur.so" \
       "$lib/timescaledb-${TIMESCALE_FROM}.so" "$lib/timescaledb-tsl-${TIMESCALE_FROM}.so" /out/lib/; \
    cp "$ext/timescaledb.control" "$ext/timescaledb--$cur.sql" "$ext/timescaledb--${TIMESCALE_FROM}--$cur.sql" /out/ext/; \
    dpkg-query -W -f='${Version}' "postgresql-${PG_MAJOR}" > /out/pg-version

# Same Ubuntu, PostgreSQL build, uid and PGDATA as the -ha image, so existing volumes start as they are.
FROM ubuntu:22.04 AS base

ARG PG_MAJOR=17
ENV PG_MAJOR=${PG_MAJOR} \
    PATH=/usr/lib/postgresql/${PG_MAJOR}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    PGDATA=/home/postgres/pgdata/data \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

COPY --from=timescale /usr/share/keyrings/postgresql.keyring /usr/share/keyrings/
COPY --from=timescale /out/pg-version /tmp/pg-version

RUN set -eu; \
    groupadd --gid 1000 postgres; \
    useradd --uid 1000 --gid 1000 --home-dir /home/postgres --shell /bin/bash postgres; \
    mkdir -p /etc/postgresql-common /home/postgres/pgdata; \
    echo 'create_main_cluster = false' > /etc/postgresql-common/createcluster.conf; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates; \
    printf '%s\n' \
      'deb [signed-by=/usr/share/keyrings/postgresql.keyring] https://apt.postgresql.org/pub/repos/apt jammy-pgdg main' \
      'deb [signed-by=/usr/share/keyrings/postgresql.keyring] https://apt-archive.postgresql.org/pub/repos/apt jammy-pgdg-archive main' \
      > /etc/apt/sources.list.d/pgdg.list; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      "postgresql-${PG_MAJOR}=$(cat /tmp/pg-version)"; \
    rm -rf /var/lib/apt/lists/*; \
    sed -ri "s/^#?(listen_addresses)\s*=\s*\S+.*/\1 = '*'/" "/usr/share/postgresql/${PG_MAJOR}/postgresql.conf.sample"; \
    grep -qx "listen_addresses = '\*'" "/usr/share/postgresql/${PG_MAJOR}/postgresql.conf.sample"; \
    chown -R postgres:postgres /home/postgres /var/run/postgresql

COPY --from=timescale /out/lib/ /usr/lib/postgresql/${PG_MAJOR}/lib/
COPY --from=timescale /out/ext/ /usr/share/postgresql/${PG_MAJOR}/extension/
COPY --from=timescale /usr/bin/timescaledb-tune /usr/local/bin/
COPY --from=timescale /docker-entrypoint.sh /
COPY --from=timescale /docker-entrypoint-initdb.d/000_install_timescaledb.sh \
                      /docker-entrypoint-initdb.d/001_timescaledb_tune.sh \
                      /docker-entrypoint-initdb.d/

FROM base AS build

RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc libc6-dev make \
       "postgresql-server-dev-${PG_MAJOR}=$(cat /tmp/pg-version)"

WORKDIR /build
COPY guard/Makefile guard/wb_explain_guard.c ./
RUN make with_llvm=no

FROM base

LABEL org.opencontainers.image.source="https://github.com/wirenboard/cloud-on-premise"
LABEL org.opencontainers.image.description="TimescaleDB for Wiren Board Cloud on-premise: the metrics schema and the EXPLAIN guard"

COPY --from=build /build/wb_explain_guard.so /usr/lib/postgresql/${PG_MAJOR}/lib/
COPY init.sql.tmpl apply-init.sh /timescale/
COPY apply-init.sh /docker-entrypoint-initdb.d/10-apply-init.sh

USER postgres
EXPOSE 5432
STOPSIGNAL SIGINT
ENTRYPOINT ["/docker-entrypoint.sh"]
# The guard sees only server-logged messages.
# telemetry_level overrides the basic level that 000_install_timescaledb.sh writes into postgresql.conf.
CMD ["postgres", "-c", "shared_preload_libraries=timescaledb,wb_explain_guard", "-c", "log_min_messages=warning", "-c", "timescaledb.telemetry_level=off"]
