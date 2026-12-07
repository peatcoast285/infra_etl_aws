#!/bin/sh
# Generate the local self-signed CA and PostgreSQL server certificate into
# local/.runtime/postgres-tls (git-ignored; private keys are never committed).
# Idempotent: existing material is kept. The server certificate carries the
# SANs every client uses (postgres for Compose/k3d/Glue, localhost and
# 127.0.0.1 for the host), so clients can use sslmode=verify-full with
# ca.crt. ponytail: no rotation, delete the directory and re-run to
# regenerate (then recreate postgres and re-run deploy so clients get the
# new ca.crt).
set -eu

DIR=${POSTGRES_TLS_DIR:-local/.runtime/postgres-tls}
if [ -f "$DIR/ca.crt" ] && [ -f "$DIR/server.crt" ] && [ -f "$DIR/server.key" ]; then
    exit 0
fi

umask 077
mkdir -p "$DIR"
tmp=$(mktemp -d "$DIR/.gen.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' > "$tmp/ca.ext"
printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:postgres,DNS:localhost,IP:127.0.0.1\n' > "$tmp/server.ext"

openssl genrsa -out "$tmp/ca.key" 2048 2>/dev/null
openssl req -new -key "$tmp/ca.key" -subj '/CN=qt-data local PostgreSQL CA' -out "$tmp/ca.csr"
openssl x509 -req -in "$tmp/ca.csr" -signkey "$tmp/ca.key" -days 3650 -sha256 -extfile "$tmp/ca.ext" -out "$tmp/ca.crt" 2>/dev/null
openssl genrsa -out "$tmp/server.key" 2048 2>/dev/null
openssl req -new -key "$tmp/server.key" -subj '/CN=postgres' -out "$tmp/server.csr"
openssl x509 -req -in "$tmp/server.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" -CAcreateserial -days 825 -sha256 -extfile "$tmp/server.ext" -out "$tmp/server.crt" 2>/dev/null

# The CA key is only needed while signing; keep the public CA, server cert,
# and server key.
mv "$tmp/ca.crt" "$tmp/server.crt" "$tmp/server.key" "$DIR/"
chmod 644 "$DIR/ca.crt" "$DIR/server.crt"
chmod 600 "$DIR/server.key"
echo "Generated local PostgreSQL TLS material in $DIR" >&2
