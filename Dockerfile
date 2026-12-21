FROM alpine:3.21

RUN apk add --no-cache mariadb mariadb-client \
    && mkdir -p /run/mysqld /var/lib/mysql /var/lib/mysql-initdb.d \
    && chown -R mysql:mysql /run/mysqld /var/lib/mysql \
    && ln -s /var/lib/mysql-initdb.d /docker-entrypoint-initdb.d \
    && ln -s /var/lib/mysql /docker-mysql-data

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

VOLUME ["/var/lib/mysql"]
EXPOSE 3306

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
