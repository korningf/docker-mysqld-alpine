FROM alpine:3.22

ENV SOCKET=/run/mysqld/mysqld.sock

RUN apk add --no-cache \
        mariadb \
        mariadb-client \
        tzdata \
    && mkdir -p /run/mysqld /var/lib/mysql /var/lib/mysql-initdb.d \
    && chown -R mysql:mysql /run/mysqld /var/lib/mysql /var/lib/mysql-initdb.d

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

EXPOSE 3306
VOLUME ["/var/lib/mysql", "/var/lib/mysql-initdb.d"]

HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=3 \
    CMD mariadb-admin --socket="${SOCKET}" ping --silent

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
