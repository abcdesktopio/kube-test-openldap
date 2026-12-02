#!/bin/bash
set -eu

#
# Limit open file descriptors (nofile) to prevent slapd from pre-allocating excessive memory.
# By default, containers often inherit a very high host limit (e.g., 1048576), causing slapd
# to consume ~700-800 MB of RAM at startup even when idle. Setting this to 1024 keeps
# memory usage minimal (< 50 MB) while handling standard workloads.
echo "Limit open file descriptors (nofile) to prevent slapd from pre-allocating excessive memory."
echo "set ulimit using LDAP_NOFILE=$LDAP_NOFILE"
ulimit -Sn "${LDAP_NOFILE}"

CONFIG_ADMIN_DN="cn=admin,cn=config"
WORK_DIR="$(mktemp -d)"

ldap_suffix() {
    local suffix="" part
    local IFS=.
    for part in ${LDAP_DOMAIN}; do
        suffix+="${suffix:+,}dc=${part}"
    done
    printf '%s' "${suffix}"
}

generate_tls_certificates() {
    if [[ -f "$LDAP_SSL_KEY" ]] && [[ -f "$LDAP_SSL_CERT" ]]; then
        echo "TLS Certificates already present. Using provided certificates"

        # TODO: validate the provided certs match domain

    else
        echo "Make self-signed certificate for ${LDAP_DOMAIN}..."
        openssl req -subj "/CN=${LDAP_DOMAIN}" \
                    -new \
                    -newkey rsa:2048 \
                    -days 365 \
                    -nodes \
                    -x509 \
                    -keyout ${LDAP_SSL_KEY} \
                    -out ${LDAP_SSL_CERT}

        chmod 600 ${LDAP_SSL_KEY}
    fi
}

create_base_entry() {
    local suffix="$1"
    cat > "${WORK_DIR}/base.ldif" <<EOF
dn: ${suffix}
objectClass: top
objectClass: dcObject
objectClass: organization
o: ${LDAP_ORGANISATION}
dc: ${LDAP_DOMAIN%%.*}
EOF
}

init_config() {
    echo "Initialize slapd configuration and database..."
    # The configuration and database are regenerated on every start
    find /etc/ldap/slapd.d /var/lib/ldap -mindepth 1 -delete

    local suffix admin_hash
    suffix="$(ldap_suffix)"
    admin_hash="$(slappasswd -h '{SSHA}' -s "${LDAP_SECRET}")"

    sed -e "s|@SUFFIX@|${suffix}|g" -e "s|@PASSWORD@|${admin_hash}|g" \
        "${CONFIG_DIR}/slapd.init.ldif" > "${WORK_DIR}/slapd.init.ldif"
    slapadd -F /etc/ldap/slapd.d -b cn=config -l "${WORK_DIR}/slapd.init.ldif"

    create_base_entry "${suffix}"
    slapadd -F /etc/ldap/slapd.d -b "${suffix}" -l "${WORK_DIR}/base.ldif"

    sed "s|ADMINPW|${admin_hash}|g" "${CONFIG_DIR}/configadminpw.ldif" > "${WORK_DIR}/configadminpw.ldif"
    slapmodify -F /etc/ldap/slapd.d -n 0 -l "${WORK_DIR}/configadminpw.ldif"
}

ldapi_ready() {
    ldapsearch -x -H ldapi:/// -b "" -s base >/dev/null 2>&1
}

start_config_slapd() {
    echo "Start slapd for configuration..."
    slapd -F /etc/ldap/slapd.d -h "ldapi:///"
    local i
    for i in $(seq 30); do
        if ldapi_ready; then
            return 0
        fi
        sleep 1
    done
    echo "slapd did not start" >&2
    exit 1
}

stop_config_slapd() {
    echo "Stop slapd for configuration..."
    kill -INT "$(cat /run/slapd/slapd.pid)"
    local i
    for i in $(seq 30); do
        if ! ldapi_ready; then
            sleep 1
            return 0
        fi
        sleep 1
    done
    echo "slapd did not stop" >&2
    exit 1
}

ldap_config_modify() {
    ldapmodify -x -H ldapi:/// -D "${CONFIG_ADMIN_DN}" -w "${LDAP_SECRET}" -f "${CONFIG_DIR}/$1"
}

configure_tls() {
    echo "Configure TLS..."
    ldap_config_modify tls.ldif
}

configure_logging() {
    echo "Configure logging..."
    ldap_config_modify logging.ldif
}

configure_msad_features() {
    echo "Configure MS-AD Extensions"
    ldap_config_modify msad.ldif
}

configure_memberof_overlay() {
    echo "Configure memberOf overlay..."
    ldap_config_modify memberof.ldif
}

force_starttls() {
    echo "Force StartTLS..."
    ldap_config_modify force-starttls.ldif
}

load_initial_data() {
    echo "Load data..."
    local data=$(find ${DATA_DIR} -maxdepth 1 -name \*_\*.ldif -type f | sort)
    local ldif target base_dn domain
    for ldif in ${data}; do
        echo "Processing file ${ldif}..."
        target="${WORK_DIR}/$(basename "${ldif}")"
        cp "${ldif}" "${target}"

        base_dn=${LDAP_BASEDN:-}
        if  [ ! -z "${base_dn}" ]; then
            echo "updating base dn dc=planetexpress,dc=com -> ${base_dn}"
            sed -i "s/dc=planetexpress,dc=com/${base_dn}/g" "${target}"
        fi

        domain=${LDAP_DOMAIN:-}
        if  [  "${domain}" != "planetexpress.com" ]; then
            echo "updating emails @planetexpress.com -> @${domain}"
            sed -i "s/@planetexpress.com/@${domain}/g" "${target}"
        fi

        ldapadd -x -H ldapi:/// \
          -D "${LDAP_BINDDN}" \
          -w "${LDAP_SECRET}" \
          -f "${target}"
    done
}


## Init

generate_tls_certificates
init_config
start_config_slapd
configure_msad_features
configure_tls
configure_logging
configure_memberof_overlay
load_initial_data
if [ "$LDAP_FORCE_STARTTLS" = "true" ]; then
    force_starttls
fi
stop_config_slapd

rm -rf "${WORK_DIR}"

echo "starting slapd"
exec /usr/sbin/slapd -F /etc/ldap/slapd.d -h "ldapi:/// ldap://0.0.0.0:10389 ldaps://0.0.0.0:10636" -d 256
