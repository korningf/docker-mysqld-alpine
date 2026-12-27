FROM alpine:3.21

RUN apk add --no-cache mariadb mariadb-client \
    && mkdir -p /run/mysqld /var/lib/mysql /docker-entrypoint-initdb.d \
    && chown -R mysql:mysql /run/mysqld /var/lib/mysql \
    && ln -s /docker-entrypoint-initdb.d /var/lib/mysql-initdb.d \
    && ln -s /var/lib/mysql /var/lib/mysql-data

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

VOLUME ["/var/lib/mysql"]
EXPOSE 3306

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
