FROM alpine

# Configuration Env Variables with defaults
ENV DATA_DIR="/opt/openldap/bootstrap/data"
ENV CONFIG_DIR="/opt/openldap/bootstrap/config"
ENV LDAP_DOMAIN=planetexpress.com
ENV LDAP_ORGANISATION="Planet Express, Inc."
ENV LDAP_BINDDN="cn=admin,dc=planetexpress,dc=com"
ENV LDAP_SECRET=GoodNewsEveryone
ENV LDAP_CA_CERT="/etc/ldap/ssl/fullchain.crt"
ENV LDAP_SSL_KEY="/etc/ldap/ssl/ldap.key"
ENV LDAP_SSL_CERT="/etc/ldap/ssl/ldap.crt"
ENV LDAP_FORCE_STARTTLS="false"
ENV LDAP_NOFILE=1024

# create slapd user 
RUN addgroup -S slapd -g 101 \
    && adduser -S -D -H -G slapd -u 100 -s /sbin/nologin slapd 


# Install slapd and requirements
RUN apk --no-cache upgrade \
    && apk --no-cache add \
        openldap \
        openldap-back-mdb \
        openldap-clients \
        openldap-overlay-memberof \
        openldap-overlay-refint \
        openssl \
        ca-certificates \
        bash \
    && mkdir -p /etc/ldap/ssl /etc/ldap/slapd.d /var/lib/ldap /bootstrap

RUN deluser ldap

# Run slapd as the non-root user slapd (the openldap package's ldap account is left unused).
# The ldapi socket defaults to /var/lib/openldap/run/ldapi, so slapd needs that directory.
RUN mkdir -p /run/slapd /var/lib/openldap/run \
    && chown -R slapd:slapd /etc/ldap/slapd.d /etc/ldap/ssl /var/lib/ldap /run/slapd /var/lib/openldap

# ADD rootfs files
ADD ./rootfs /

# VOLUME ["/etc/ldap/slapd.d", "/etc/ldap/ssl", "/var/lib/ldap", "/run/slapd"]

EXPOSE 10389 10636

CMD ["/usr/local/bin/docker-entrypoint.sh"]

# Add a healthcheck script
RUN echo '#!/bin/sh' > /healthcheck.sh && \
    echo 'LDAPTLS_REQCERT=never ldapsearch -H ldap://127.0.0.1:10389 -ZZ -D "${LDAP_BINDDN}" -w "${LDAP_SECRET}" -b "${LDAP_BINDDN#*,}" -s base >/dev/null 2>&1 || exit 1' >> /healthcheck.sh && \
    chmod +x /healthcheck.sh

USER slapd

HEALTHCHECK CMD /healthcheck.sh
