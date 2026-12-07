package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestFixture(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	host, url := "esterium-ci.home.arpa", "http://127.0.0.1:41234/issuer.crl"
	f, err := generateFixture(host, url, now)
	if err != nil {
		t.Fatal(err)
	}
	root, err := x509.ParseCertificate(f.Root)
	if err != nil {
		t.Fatal(err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(root)
	crl, err := x509.ParseRevocationList(f.CRL)
	if err != nil {
		t.Fatal(err)
	}
	if err := crl.CheckSignatureFrom(root); err != nil {
		t.Fatal(err)
	}
	if crl.ThisUpdate.After(now) || !crl.NextUpdate.After(now) || len(crl.RevokedCertificateEntries) != 1 {
		t.Fatal("invalid CRL")
	}
	for _, c := range []struct {
		name     string
		der, key []byte
		revoked  bool
	}{{"good", f.Good, f.GoodKey, false}, {"revoked", f.Revoked, f.RevokedKey, true}} {
		t.Run(c.name, func(t *testing.T) {
			cert, e := x509.ParseCertificate(c.der)
			if e != nil {
				t.Fatal(e)
			}
			if _, e = cert.Verify(x509.VerifyOptions{DNSName: host, Roots: roots, CurrentTime: now}); e != nil {
				t.Fatal(e)
			}
			if len(cert.CRLDistributionPoints) != 1 || cert.CRLDistributionPoints[0] != url || cert.NotAfter.After(root.NotAfter) {
				t.Fatal("bad issuer/CDP")
			}
			if _, e = tls.X509KeyPair(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.der}), pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: c.key})); e != nil {
				t.Fatal(e)
			}
			revoked := cert.SerialNumber.Cmp(crl.RevokedCertificateEntries[0].SerialNumber) == 0
			if revoked != c.revoked {
				t.Fatal("wrong revocation status")
			}
		})
	}
	dir := t.TempDir()
	if err = writeFixture(dir, host, url, f); err != nil {
		t.Fatal(err)
	}
	names, err := os.ReadDir(dir)
	if err != nil || len(names) != 8 {
		t.Fatal("unexpected files", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "ready.json"))
	if err != nil {
		t.Fatal(err)
	}
	var ready map[string]string
	if json.Unmarshal(raw, &ready) != nil || ready["host"] != host || ready["crlURL"] != url || len(ready["goodLeafSHA256"]) != 64 {
		t.Fatal("bad receipt")
	}
	if err = writeFixture(dir, host, url, f); err == nil {
		t.Fatal("overwrote fixture")
	}
	after, err := os.ReadFile(filepath.Join(dir, "ready.json"))
	if err != nil || !bytes.Equal(raw, after) {
		t.Fatal("existing receipt changed")
	}
}
