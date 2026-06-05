#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
#  Full setup script — generates all certs, keys, and config files
#  Run: chmod +x setup.sh && ./setup.sh
# ═══════════════════════════════════════════════════════════════════
set -euo pipefail

# ── Clean up previous runs ─────────────────────────────────────────
echo "Cleaning up previous generated files..."
rm -rf certs/ssl/* certs/mds-keypair.pem certs/mds-public.pem
rm -rf kafka/jaas/*
rm -rf ldap/bootstrap.ldif
echo "✓ Cleanup complete."

# ── Directories ────────────────────────────────────────────────────
mkdir -p certs/ssl
mkdir -p kafka/jaas # Recreate after cleanup
mkdir -p ldap

PASSWORD="password123"
VALIDITY=3650
CA_CN="kafka-ca"
DOMAIN="company.com"

echo "════════════════════════════════════════"
echo " Step 1: Generate CA"
echo "════════════════════════════════════════"

# Generate CA private key + self-signed cert
openssl req -new -x509 -keyout certs/ssl/ca-key.pem \
  -out certs/ssl/ca-cert.pem \
  -days ${VALIDITY} \
  -passout pass:${PASSWORD} \
  -subj "/CN=${CA_CN}/OU=kafka/O=company/L=City/ST=State/C=US"

echo "✓ CA generated"

# ── Function to create keystore + truststore for a component ───────
create_keystore() {
  local NAME=$1
  local CN=$2
  local SAN_EXT="SAN=DNS:${CN},DNS:${NAME},DNS:localhost,IP:127.0.0.1"

  echo "────────────────────────────────────────"
  echo " Creating keystore for: ${NAME}"
  echo "────────────────────────────────────────"

  # 1. Generate keystore with private key
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias ${NAME} \
    -validity ${VALIDITY} \
    -genkey \
    -keyalg RSA \
    -keysize 2048 \
    -storepass ${PASSWORD} \
    -keypass ${PASSWORD} \
    -dname "CN=${CN},OU=kafka,O=company,L=City,ST=State,C=US" \
    -ext "${SAN_EXT}" \
    -noprompt

  # 2. Export CSR
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias ${NAME} \
    -certreq \
    -file certs/ssl/${NAME}.csr \
    -storepass ${PASSWORD} \
    -ext "${SAN_EXT}" \
    -noprompt

  # 3. Sign with CA
  openssl x509 -req \
    -CA certs/ssl/ca-cert.pem \
    -CAkey certs/ssl/ca-key.pem \
    -in certs/ssl/${NAME}.csr \
    -out certs/ssl/${NAME}-signed.pem \
    -days ${VALIDITY} \
    -copy_extensions copyall \
    -CAcreateserial \
    -passin pass:${PASSWORD}

  # 4. Import CA cert into keystore
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias CARoot \
    -import \
    -file certs/ssl/ca-cert.pem \
    -storepass ${PASSWORD} \
    -noprompt

  # 5. Import signed cert into keystore
  keytool -keystore certs/ssl/kafka.${NAME}.keystore.jks \
    -alias ${NAME} \
    -import \
    -file certs/ssl/${NAME}-signed.pem \
    -storepass ${PASSWORD} \
    -noprompt

  echo "✓ Keystore created: certs/ssl/kafka.${NAME}.keystore.jks"
}

echo "════════════════════════════════════════"
echo " Step 2: Generate Truststore"
echo "════════════════════════════════════════"

keytool -keystore certs/ssl/kafka.truststore.jks \
  -alias CARoot \
  -import \
  -file certs/ssl/ca-cert.pem \
  -storepass ${PASSWORD} \
  -noprompt

echo "✓ Truststore created: certs/ssl/kafka.truststore.jks"

echo "════════════════════════════════════════"
echo " Step 3: Generate component keystores"
echo "════════════════════════════════════════"

create_keystore "controller1"     "controller1"
create_keystore "controller2"     "controller2"
create_keystore "controller3"     "controller3"
create_keystore "broker1"         "broker1"
create_keystore "broker2"         "broker2"
create_keystore "broker3"         "broker3"
create_keystore "schema-registry" "schema-registry"
create_keystore "control-center"  "control-center"

echo "════════════════════════════════════════"
echo " Step 4: Generate MDS RSA keypair"
echo "════════════════════════════════════════"
openssl genrsa -out certs/mds-keypair.pem 2048 # MDS token signing keypair (RS256)
openssl rsa -in certs/mds-keypair.pem -pubout -out certs/mds-public.pem # Extract public key

echo "✓ MDS keypair generated"

echo "════════════════════════════════════════"
echo " Step 5: Create credential files"
echo "════════════════════════════════════════"

# dub entrypoint requires these as FILES not inline passwords
for NAME in controller1 controller2 controller3 broker1 broker2 broker3 schema-registry control-center; do
  echo -n "${PASSWORD}" > certs/ssl/${NAME}_key_creds
  echo -n "${PASSWORD}" > certs/ssl/${NAME}_keystore_creds
  echo -n "${PASSWORD}" > certs/ssl/${NAME}_truststore_creds
  echo "✓ Credential files for ${NAME}"
done

echo "════════════════════════════════════════"
echo " Step 6: Create JAAS config"
echo "════════════════════════════════════════"

cat > kafka/jaas/kafka_server_jaas.conf << 'EOF'
KafkaServer {
    org.apache.kafka.common.security.plain.PlainLoginModule required
    username="admin"
    password="admin-secret"
    user_admin="admin-secret";
};

KafkaClient {
    org.apache.kafka.common.security.plain.PlainLoginModule required
    username="admin"
    password="admin-secret";
};
EOF

echo "✓ JAAS config created"

echo "════════════════════════════════════════"
echo " Step 7: Create Client Admin Properties"
echo "════════════════════════════════════════"

cat > certs/ssl/client-admin.properties << EOF
sasl.mechanism=PLAIN
security.protocol=SASL_SSL
ssl.truststore.location=/etc/kafka/secrets/kafka.truststore.jks
ssl.truststore.password=${PASSWORD}
ssl.endpoint.identification.algorithm=
sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="kafka-admin" password="Admin@1234";
EOF
echo "✓ client-admin.properties created"

echo "════════════════════════════════════════"
echo " Step 8: Create LDAP bootstrap"
echo "════════════════════════════════════════"

cat > ldap/bootstrap.ldif << 'EOF'
# ── Organizational Units ──────────────────────────────────────────
dn: ou=users,dc=company,dc=com
objectClass: organizationalUnit
ou: users

dn: ou=groups,dc=company,dc=com
objectClass: organizationalUnit
ou: groups

# ── Users ─────────────────────────────────────────────────────────
dn: cn=kafka-admin,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: kafka-admin
sn: Admin
mail: kafka-admin@company.com
userPassword: Admin@1234

dn: cn=dev-alice,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: dev-alice
sn: Alice
mail: dev-alice@company.com
userPassword: Dev@1234

dn: cn=dev-bob,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: dev-bob
sn: Bob
mail: dev-bob@company.com
userPassword: DevBob@1234

dn: cn=deepak,ou=users,dc=company,dc=com
objectClass: inetOrgPerson
objectClass: organizationalPerson
objectClass: person
cn: deepak
sn: Nishad
mail: deepak@company.com
userPassword: Deepak@123

# ── Groups ────────────────────────────────────────────────────────
dn: cn=kafka-admins,ou=groups,dc=company,dc=com
objectClass: groupOfNames
cn: kafka-admins
member: cn=kafka-admin,ou=users,dc=company,dc=com

dn: cn=kafka-developers,ou=groups,dc=company,dc=com
objectClass: groupOfNames
cn: kafka-developers
member: cn=dev-alice,ou=users,dc=company,dc=com
member: cn=dev-bob,ou=users,dc=company,dc=com
member: cn=deepak,ou=users,dc=company,dc=com
EOF

echo "✓ LDAP bootstrap.ldif created"

echo ""
echo "════════════════════════════════════════"
echo " All files generated successfully!"
echo "════════════════════════════════════════"
echo ""
echo "Directory structure:"
find certs kafka ldap -type f | sort
echo ""
echo "Now run: docker compose up -d"