#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
#  Complete Fixed Setup Script
# ═══════════════════════════════════════════════════════════════════
set -euo pipefail

echo "Cleaning up..."
rm -rf certs/ssl/* certs/mds-keypair.pem certs/mds-public.pem
rm -rf kafka/jaas/*
rm -rf ldap/bootstrap.ldif
mkdir -p certs/ssl kafka/jaas ldap scripts

PASSWORD="password123"
VALIDITY=3650
CA_CN="kafka-ca"

# ── Generate CA ────────────────────────────────────────────────────
echo "Generating CA..."
openssl req -new -x509 \
  -keyout certs/ssl/ca-key.pem \
  -out certs/ssl/ca-cert.pem \
  -days ${VALIDITY} \
  -passout pass:${PASSWORD} \
  -subj "/CN=${CA_CN}/OU=kafka/O=company/L=City/ST=State/C=US"

# ── Keystore Function ──────────────────────────────────────────────
create_keystore() {
  local NAME=$1
  local CN=$2
  echo "  Creating keystore for ${NAME}..."

  # Generate key pair
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias ${NAME} \
    -validity ${VALIDITY} \
    -genkey -keyalg RSA -keysize 2048 \
    -storepass ${PASSWORD} -keypass ${PASSWORD} \
    -dname "CN=${CN},OU=kafka,O=company,L=City,ST=State,C=US" \
    -ext "SAN=DNS:${CN},DNS:${NAME},DNS:localhost,IP:127.0.0.1" \
    -noprompt

  # Generate CSR
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias ${NAME} \
    -certreq \
    -file certs/ssl/${NAME}.csr \
    -storepass ${PASSWORD} \
    -ext "SAN=DNS:${CN},DNS:${NAME},DNS:localhost,IP:127.0.0.1" \
    -noprompt

  # Sign with CA
  openssl x509 -req \
    -CA certs/ssl/ca-cert.pem \
    -CAkey certs/ssl/ca-key.pem \
    -in certs/ssl/${NAME}.csr \
    -out certs/ssl/${NAME}-signed.pem \
    -days ${VALIDITY} \
    -copy_extensions copyall \
    -CAcreateserial \
    -passin pass:${PASSWORD}

  # Import CA cert into keystore
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias CARoot \
    -import \
    -file certs/ssl/ca-cert.pem \
    -storepass ${PASSWORD} \
    -noprompt

  # Import signed cert into keystore
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias ${NAME} \
    -import \
    -file certs/ssl/${NAME}-signed.pem \
    -storepass ${PASSWORD} \
    -noprompt
}

# ── Truststore ─────────────────────────────────────────────────────
echo "Generating truststore..."
keytool -keystore certs/ssl/kafka.truststore.jks \
  -alias CARoot \
  -import \
  -file certs/ssl/ca-cert.pem \
  -storepass ${PASSWORD} \
  -noprompt

# ── Keystores ──────────────────────────────────────────────────────
echo "Generating keystores..."
for comp in controller1 controller2 controller3 \
            broker1 broker2 broker3 \
            schema-registry control-center; do
  create_keystore "$comp" "$comp"
done

# ── MDS RSA Keys ───────────────────────────────────────────────────
echo "Generating MDS RSA keys..."
openssl genrsa -out certs/mds-keypair.pem 2048
openssl rsa -in certs/mds-keypair.pem -pubout -out certs/mds-public.pem

# ── Credential Files ───────────────────────────────────────────────
echo "Generating credential files..."
for NAME in controller1 controller2 controller3 \
            broker1 broker2 broker3 \
            schema-registry control-center; do
  echo -n "${PASSWORD}" > certs/ssl/${NAME}_key_creds
  echo -n "${PASSWORD}" > certs/ssl/${NAME}_keystore_creds
  echo -n "${PASSWORD}" > certs/ssl/${NAME}_truststore_creds
done

# ── JAAS Config ────────────────────────────────────────────────────
# IMPORTANT:
# KafkaServer block credentials = what THIS broker uses when it
# connects as a CLIENT to other brokers (inter-broker SASL).
# Must match a valid LDAP user.
echo "Generating JAAS config..."
cat > kafka/jaas/kafka_server_jaas.conf << 'JAASEOF'
KafkaServer {
    org.apache.kafka.common.security.plain.PlainLoginModule required
    username="kafka-admin"
    password="Admin@1234";
};

KafkaClient {
    org.apache.kafka.common.security.plain.PlainLoginModule required
    username="kafka-admin"
    password="Admin@1234";
};
JAASEOF

# ── LDAP Bootstrap ─────────────────────────────────────────────────
# RULES:
# 1. No trailing spaces after any value
# 2. No inline comments (# is NOT valid after a value in LDIF)
# 3. userPassword must be plain text here - OpenLDAP will hash it
# 4. uid attribute is required for inetOrgPerson
echo "Generating LDAP bootstrap.ldif..."
cat > ldap/bootstrap.ldif << 'LDIFEOF'
dn: ou=users,dc=company,dc=com
objectClass: organizationalUnit
ou: users

dn: ou=groups,dc=company,dc=com
objectClass: organizationalUnit
ou: groups

dn: cn=kafka-admin,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: kafka-admin
sn: Admin
uid: kafka-admin
userPassword: Admin@1234

dn: cn=admin,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: admin
sn: Admin
uid: admin
userPassword: Admin@1234

dn: cn=broker1,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: broker1
sn: Broker
uid: broker1
userPassword: broker-secret

dn: cn=broker2,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: broker2
sn: Broker
uid: broker2
userPassword: broker-secret

dn: cn=broker3,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: broker3
sn: Broker
uid: broker3
userPassword: broker-secret

dn: cn=schema-registry,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: schema-registry
sn: SchemaRegistry
uid: schema-registry
userPassword: schema-secret

dn: cn=control-center,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: control-center
sn: ControlCenter
uid: control-center
userPassword: cc-secret

dn: cn=connect,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: connect
sn: Connect
uid: connect
userPassword: connect-secret

dn: cn=kafka-admins,ou=groups,dc=company,dc=com
objectClass: groupOfNames
cn: kafka-admins
member: cn=kafka-admin,ou=users,dc=company,dc=com
member: cn=admin,ou=users,dc=company,dc=com

dn: cn=kafka-developers,ou=groups,dc=company,dc=com
objectClass: groupOfNames
cn: kafka-developers
member: cn=kafka-admin,ou=users,dc=company,dc=com
LDIFEOF

# ── Verifications ──────────────────────────────────────────────────
echo ""
echo "═══ Verifying generated files ═══"

# Verify JAAS
echo "JAAS config:"
cat kafka/jaas/kafka_server_jaas.conf
echo ""

# Verify LDIF - check for trailing whitespace and show passwords
echo "Checking LDIF for issues..."
python3 << 'PYEOF'
import sys
errors = []
with open('ldap/bootstrap.ldif', 'r') as f:
    for i, line in enumerate(f, 1):
        raw = line.rstrip('\n')
        if raw != raw.rstrip():
            errors.append(f'  Line {i} trailing whitespace: {repr(raw)}')
        if 'userPassword' in raw:
            print(f'  Line {i}: {repr(raw)}')
if errors:
    print('ERRORS FOUND:')
    for e in errors:
        print(e)
    sys.exit(1)
else:
    print('  ✓ No trailing whitespace')
PYEOF

# Verify MDS keys
echo ""
echo "MDS keys:"
ls -la certs/mds-keypair.pem certs/mds-public.pem
openssl rsa -in certs/mds-keypair.pem -check -noout && echo "  ✓ Private key valid"
openssl rsa -pubin -in certs/mds-public.pem -noout && echo "  ✓ Public key valid"

# Verify keystores
echo ""
echo "Keystores:"
for NAME in controller1 controller2 controller3 \
            broker1 broker2 broker3 \
            schema-registry control-center; do
  if [ -f "certs/ssl/kafka.${NAME}.keystore.jks" ]; then
    echo "  ✓ kafka.${NAME}.keystore.jks"
  else
    echo "  ✗ MISSING: kafka.${NAME}.keystore.jks"
    exit 1
  fi
done

# Verify credential files
echo ""
echo "Credential files:"
for NAME in controller1 controller2 controller3 \
            broker1 broker2 broker3 \
            schema-registry control-center; do
  for suffix in key_creds keystore_creds truststore_creds; do
    f="certs/ssl/${NAME}_${suffix}"
    if [ -f "$f" ]; then
      echo "  ✓ ${NAME}_${suffix}"
    else
      echo "  ✗ MISSING: ${NAME}_${suffix}"
      exit 1
    fi
  done
done

echo ""
echo "═══════════════════════════════════════"
echo "✓ Setup complete!"
echo ""
echo "Next steps:"
echo "  1. docker compose down -v"
echo "  2. docker compose up -d openldap"
echo "  3. sleep 20"
echo "  4. Verify LDAP: docker exec openldap ldapwhoami -x -H ldap://localhost:389 -D 'cn=kafka-admin,ou=users,dc=company,dc=com' -w 'Admin@1234'"
echo "  5. docker compose up -d"
echo "═══════════════════════════════════════"