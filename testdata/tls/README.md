# tls fixtures

Certificates for the tests of [`cosmic.tls`] and the TLS listeners of
[`cosmic.net`]. The keys are for these tests alone: they guard nothing.

- `ca.pem`: a P-256 CA, "cosmic test CA", the root a test client trusts.
- `a.pem`, `a.key`: a P-256 leaf for `localhost` and `*.a.test`.
- `b.pem`, `b.key`: an RSA 2048 leaf for `b.test` and the IP address
  127.0.0.1.
- `a-encrypted.key`: `a.key`, encrypted under the password `cosmic`
  (`openssl pkcs8 -topk8 -in a.key -v2 aes-256-cbc -passout pass:cosmic`),
  which a configuration refuses rather than asks for.
- `c.pem`: `a.key`'s leaf again, valid only in January 2020, so expired.
- `d.pem`: `a.key`'s leaf for `localhost` alone, signed by `a.key`
  itself, so a client that trusts `d.pem` takes it: what the fake
  ACME CA of the tests of [`Acme.auto`] issues.
- `e.pem`: `a.key`'s leaf for `localhost` and `*.a.test`, signed by
  `a.key` itself and valid only from 2125-01-01 to 2126-01-01, so not
  yet valid.
- `client-ca.pem`: a P-256 CA, "cosmic test client CA", the root a
  server that asks for client certificates trusts.
- `client.pem`, `client.key`: a P-256 client leaf it signed, "cosmic
  test client", for the URI `spiffe://cosmic.test/client` and the email
  `client@cosmic.test`, for client authentication alone.
- `explicit-ca.pem`: a P-256 CA, "cosmic test explicit CA".
- `explicit.pem`, `explicit.key`: a P-256 client leaf and the
  intermediate that signed it, which `explicit-ca.pem` signed. The
  intermediate's key spells out its curve instead of naming it, which a
  verification refuses once it has the whole chain.

Each leaf is signed by its CA (`d.pem` by itself) and valid from
2026-01-01 to 2126-01-01 but `c.pem`, `e.pem` and `explicit.pem`; each
CA, and what `explicit.pem` holds, is valid from when it was made, for a
hundred years. They were made with OpenSSL 3.0 (the
clients' as the second and third blocks show, with `ca.cnf` copying no
extensions):

```sh
openssl ecparam -name prime256v1 -genkey -noout -out ca.key
openssl req -x509 -new -key ca.key -sha256 -days 36500 -subj "/CN=cosmic test CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" -out ca.pem
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out a.key
openssl genrsa -out b.key 2048
openssl req -new -key a.key -subj "/CN=localhost" -out a.csr
openssl req -new -key b.key -subj "/CN=b.test" -out b.csr
printf 'subjectAltName=DNS:localhost,DNS:*.a.test\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > a.ext
printf 'subjectAltName=DNS:b.test,IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > b.ext
# ca.cnf: a minimal `openssl ca` configuration, policy commonName=supplied.
openssl ca -batch -config ca.cnf -cert ca.pem -keyfile ca.key -in a.csr -extfile a.ext -notext \
  -startdate 20260101000000Z -enddate 21260101000000Z -out a.pem
openssl ca -batch -config ca.cnf -cert ca.pem -keyfile ca.key -in b.csr -extfile b.ext -notext \
  -startdate 20260101000000Z -enddate 21260101000000Z -out b.pem
openssl ca -batch -config ca.cnf -cert ca.pem -keyfile ca.key -in a.csr -extfile a.ext -notext \
  -startdate 20200101000000Z -enddate 20200201000000Z -out c.pem
printf 'subjectAltName=DNS:localhost\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > d.ext
openssl ca -batch -selfsign -config ca.cnf -keyfile a.key -in a.csr -extfile d.ext -notext \
  -startdate 20260101000000Z -enddate 21260101000000Z -out d.pem
openssl ca -batch -selfsign -config ca.cnf -keyfile a.key -in a.csr -extfile a.ext -notext \
  -startdate 21250101000000Z -enddate 21260101000000Z -out e.pem
```

```sh
openssl ecparam -name prime256v1 -genkey -noout -out client-ca.key
openssl req -x509 -new -key client-ca.key -sha256 -days 36500 -subj "/CN=cosmic test client CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" -out client-ca.pem
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out client.key
openssl req -new -key client.key -subj "/CN=cosmic test client" -out client.csr
printf 'subjectAltName=URI:spiffe://cosmic.test/client,email:client@cosmic.test\nbasicConstraints=CA:FALSE\nextendedKeyUsage=clientAuth\n' > client.ext
openssl ca -batch -config ca.cnf -cert client-ca.pem -keyfile client-ca.key -in client.csr -extfile client.ext -notext \
  -startdate 20260101000000Z -enddate 21260101000000Z -out client.pem
```

```sh
openssl ecparam -name prime256v1 -genkey -noout -out explicit-ca.key
openssl req -x509 -new -key explicit-ca.key -sha256 -days 36500 -subj "/CN=cosmic test explicit CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" -out explicit-ca.pem
openssl ecparam -name prime256v1 -genkey -noout -param_enc explicit -out explicit-mid.key
openssl req -new -key explicit-mid.key -subj "/CN=cosmic test explicit intermediate" -out mid.csr
printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\n' > mid.ext
openssl x509 -req -in mid.csr -CA explicit-ca.pem -CAkey explicit-ca.key -set_serial 2 -days 36500 -sha256 -extfile mid.ext -out mid.pem
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out explicit.key
openssl req -new -key explicit.key -subj "/CN=cosmic test explicit client" -out explicit.csr
printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=clientAuth\n' > explicit.ext
openssl x509 -req -in explicit.csr -CA mid.pem -CAkey explicit-mid.key -set_serial 3 -days 36500 -sha256 -extfile explicit.ext -out leaf.pem
cat leaf.pem mid.pem > explicit.pem
```

[`Acme.auto`]: ../../cosmic/acme.tl
[`cosmic.net`]: ../../cosmic/net.tl
[`cosmic.tls`]: ../../cosmic/tls.tl
