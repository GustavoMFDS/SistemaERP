package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestIssuerLifetimeFlag(t *testing.T) {
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	for _, tc := range []struct {
		name      string
		rootHours int
		strict    bool
		want      string
	}{
		{"legacy-short-issuer", 12, false, ""},
		{"strict-valid-issuer", 48, true, ""},
		{"strict-short-issuer", 12, true, "outlives"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rk, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
			if err != nil {
				t.Fatal(err)
			}
			rt := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Synthetic root"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Duration(tc.rootHours) * time.Hour), BasicConstraintsValid: true, IsCA: true, KeyUsage: x509.KeyUsageCertSign}
			rd, err := x509.CreateCertificate(rand.Reader, rt, rt, &rk.PublicKey, rk)
			if err != nil {
				t.Fatal(err)
			}
			r, err := x509.ParseCertificate(rd)
			if err != nil {
				t.Fatal(err)
			}
			lk, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
			if err != nil {
				t.Fatal(err)
			}
			lt := &x509.Certificate{SerialNumber: big.NewInt(2), DNSNames: []string{"erp.shop.test"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
			ld, err := x509.CreateCertificate(rand.Reader, lt, r, &lk.PublicKey, rk)
			if err != nil {
				t.Fatal(err)
			}
			kd, err := x509.MarshalPKCS8PrivateKey(lk)
			if err != nil {
				t.Fatal(err)
			}
			rb := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rd})
			cb := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: ld})
			kb := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: kd})
			dir := t.TempDir()
			root, cert, key := filepath.Join(dir, "root.pem"), filepath.Join(dir, "server.pem"), filepath.Join(dir, "server.key")
			for p, b := range map[string][]byte{root: rb, cert: cb, key: kb} {
				if err := os.WriteFile(p, b, 0600); err != nil {
					t.Fatal(err)
				}
			}
			rp, lp := sha256.Sum256(rb), sha256.Sum256(ld)
			args := []string{"-origin", "https://erp.shop.test:8443", "-port", "8443", "-root-file", root, "-cert-file", cert, "-key-file", key, "-root-file-sha256", hex.EncodeToString(rp[:]), "-leaf-sha256", hex.EncodeToString(lp[:])}
			if tc.strict {
				args = append(args, "-require-issuer-lifetime")
			}
			if tc.name == "strict-valid-issuer" {
				oldTemplate := &x509.Certificate{SerialNumber: big.NewInt(3), DNSNames: []string{"erp.shop.test"}, NotBefore: now.Add(-48 * time.Hour), NotAfter: now.Add(-time.Hour)}
				oldDER, err := x509.CreateCertificate(rand.Reader, oldTemplate, r, &lk.PublicKey, rk)
				if err != nil {
					t.Fatal(err)
				}
				oldPath := filepath.Join(dir, "old.pem")
				if err := os.WriteFile(oldPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: oldDER}), 0600); err != nil {
					t.Fatal(err)
				}
				for _, bc := range []struct {
					name, path, state, code, scope string
					strict, ok                     bool
				}{
					{"expired-admitted", oldPath, "Stopped", "11", "192.168.1.0/24", true, true},
					{"valid-old-refused", cert, "Stopped", "11", "192.168.1.0/24", true, false},
					{"running-refused", oldPath, "Running", "11", "192.168.1.0/24", true, false},
					{"wrong-code-refused", oldPath, "Stopped", "25", "192.168.1.0/24", true, false},
					{"public-scope-refused", oldPath, "Stopped", "11", "8.8.8.0/24", true, false},
					{"strict-mode-required", oldPath, "Stopped", "11", "192.168.1.0/24", false, false},
					{"missing-old-refused", "", "Stopped", "11", "192.168.1.0/24", true, false},
					{"overflow-code-refused", oldPath, "Stopped", "4294967307", "192.168.1.0/24", true, false},
				} {
					t.Run(bc.name, func(t *testing.T) {
						a := append([]string(nil), args...)
						if !bc.strict {
							a = a[:len(a)-1]
						}
						a = append(a, "-expired-baseline-cert-file", bc.path, "-expired-baseline-key-file", key, "-expired-baseline-scope", bc.scope, "-expired-baseline-service-state", bc.state, "-expired-baseline-win32-exit", "1066", "-expired-baseline-service-exit", bc.code)
						if err := run(a, now); (err == nil) != bc.ok {
							t.Fatalf("expected success=%v, got %v", bc.ok, err)
						}
					})
				}
				t.Run("expired-key-proof", func(t *testing.T) {
					wrongDER, err := x509.MarshalPKCS8PrivateKey(rk)
					if err != nil {
						t.Fatal(err)
					}
					wrongPath := filepath.Join(dir, "wrong.key")
					if err := os.WriteFile(wrongPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: wrongDER}), 0600); err != nil {
						t.Fatal(err)
					}
					baseline := append(append([]string(nil), args...), "-expired-baseline-cert-file", oldPath, "-expired-baseline-scope", "192.168.1.0/24", "-expired-baseline-service-state", "Stopped", "-expired-baseline-win32-exit", "1066", "-expired-baseline-service-exit", "11")
					for _, oldKey := range []string{"", wrongPath} {
						a := append(append([]string(nil), baseline...), "-expired-baseline-key-file", oldKey)
						if err := run(a, now); err == nil {
							t.Fatal("accepted missing or mismatched installed key")
						}
					}
				})
			}

			err = run(args, now)
			if tc.want == "" {
				if err != nil {
					t.Fatal(err)
				}
			} else if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("want %q; got %v", tc.want, err)
			}
			for p, b := range map[string][]byte{root: rb, cert: cb, key: kb} {
				got, e := os.ReadFile(p)
				if e != nil || string(got) != string(b) {
					t.Fatal("input changed")
				}
			}
		})
	}
}
