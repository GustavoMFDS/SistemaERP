package lanrotation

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
	"strings"
	"testing"
	"time"
)

func TestExpiredReplacementChain(t *testing.T) {
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	host := "esterium.home.arpa"
	b := ExpiredBaseline{"Stopped", 1066, 11, "https://" + host + ":8443", 8443, "192.168.1.0/24", expiredFixtureLeaf(t, host, now.Add(-48*time.Hour), now.Add(-time.Hour), false)}
	newKey := func() *ecdsa.PrivateKey {
		t.Helper()
		k, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if e != nil {
			t.Fatal(e)
		}
		return k
	}
	issue := func(template, parent *x509.Certificate, pub, signer *ecdsa.PrivateKey) *x509.Certificate {
		t.Helper()
		der, e := x509.CreateCertificate(rand.Reader, template, parent, &pub.PublicKey, signer)
		if e != nil {
			t.Fatal(e)
		}
		c, e := x509.ParseCertificate(der)
		if e != nil {
			t.Fatal(e)
		}
		return c
	}
	certPEM := func(c *x509.Certificate) []byte {
		return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.Raw})
	}
	keyPEM := func(k *ecdsa.PrivateKey) []byte {
		t.Helper()
		der, e := x509.MarshalPKCS8PrivateKey(k)
		if e != nil {
			t.Fatal(e)
		}
		return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	}
	for _, tc := range []struct {
		name                                                                                                   string
		rootHours, intermediateHours, leafHours, issuerStartHours                                              int
		useIntermediate, wrongHost, wrongKey, wrongPin, noRoot, directTrust, wrongEKU, notYetValid, wrongScope bool
		want                                                                                                   string
	}{
		{name: "valid-direct-issuer", rootHours: 48, leafHours: 24},
		{name: "valid-intermediate", rootHours: 72, intermediateHours: 48, leafHours: 24, useIntermediate: true},
		{name: "issuer-expiry-equality", rootHours: 24, leafHours: 24},
		{name: "short-root", rootHours: 12, leafHours: 24, want: "outlives"},
		{name: "leaf-predates-root", rootHours: 48, leafHours: 24, issuerStartHours: -24, want: "predates"},
		{name: "leaf-predates-intermediate", rootHours: 72, intermediateHours: 48, leafHours: 24, useIntermediate: true, issuerStartHours: -24, want: "predates"},
		{name: "short-intermediate", rootHours: 72, intermediateHours: 12, leafHours: 24, useIntermediate: true, want: "outlives"},
		{name: "short-root-behind-intermediate", rootHours: 12, intermediateHours: 48, leafHours: 24, useIntermediate: true, want: "outlives"},
		{name: "expired-root", rootHours: -1, leafHours: 24, want: "verification failed"},
		{name: "expired-intermediate", rootHours: 72, intermediateHours: -1, leafHours: 24, useIntermediate: true, want: "verification failed"},
		{name: "expired-new-leaf", rootHours: 48, leafHours: -1, want: "verification failed"},
		{name: "future-new-leaf", rootHours: 48, leafHours: 24, notYetValid: true, want: "verification failed"},
		{name: "wrong-host", rootHours: 48, leafHours: 24, wrongHost: true, want: "verification failed"},
		{name: "wrong-key", rootHours: 48, leafHours: 24, wrongKey: true, want: "key pair"},
		{name: "wrong-pin", rootHours: 48, leafHours: 24, wrongPin: true, want: "pin mismatch"},
		{name: "untrusted-root", rootHours: 48, leafHours: 24, noRoot: true, want: "verification failed"},
		{name: "direct-leaf-trust", rootHours: 48, leafHours: 24, directTrust: true, want: "lacks CA path"},
		{name: "wrong-eku", rootHours: 48, leafHours: 24, wrongEKU: true, want: "verification failed"},
		{name: "scope-change-refused", rootHours: 48, leafHours: 24, wrongScope: true, want: "unchanged origin and scope"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rk := newKey()
			rt := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Synthetic root"}, NotBefore: now.Add(-48 * time.Hour), NotAfter: now.Add(time.Duration(tc.rootHours) * time.Hour), BasicConstraintsValid: true, IsCA: true, KeyUsage: x509.KeyUsageCertSign}
			if tc.issuerStartHours != 0 && !tc.useIntermediate {
				rt.NotBefore = now.Add(time.Duration(tc.issuerStartHours) * time.Hour)
			}
			root := issue(rt, rt, rk, rk)
			issuer, signer := root, rk
			var intermediate *x509.Certificate
			if tc.useIntermediate {
				ik := newKey()
				it := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "Synthetic intermediate"}, NotBefore: now.Add(-48 * time.Hour), NotAfter: now.Add(time.Duration(tc.intermediateHours) * time.Hour), BasicConstraintsValid: true, IsCA: true, KeyUsage: x509.KeyUsageCertSign}
				if tc.issuerStartHours != 0 {
					it.NotBefore = now.Add(time.Duration(tc.issuerStartHours) * time.Hour)
				}
				intermediate = issue(it, root, ik, rk)
				issuer, signer = intermediate, ik
			}
			lk := newKey()
			dns := host
			if tc.wrongHost {
				dns = "other.home.arpa"
			}
			eku := x509.ExtKeyUsageServerAuth
			if tc.wrongEKU {
				eku = x509.ExtKeyUsageClientAuth
			}
			start := now.Add(-48 * time.Hour)
			if tc.notYetValid {
				start = now.Add(time.Hour)
			}
			lt := &x509.Certificate{SerialNumber: big.NewInt(3), DNSNames: []string{dns}, NotBefore: start, NotAfter: now.Add(time.Duration(tc.leafHours) * time.Hour), BasicConstraintsValid: true, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{eku}}
			leaf := issue(lt, issuer, lk, signer)
			bundle := certPEM(leaf)
			if intermediate != nil {
				bundle = append(bundle, certPEM(intermediate)...)
			}
			roots := x509.NewCertPool()
			if tc.directTrust {
				roots.AddCert(leaf)
			} else if !tc.noRoot {
				roots.AddCert(root)
			}
			digest := sha256.Sum256(leaf.Raw)
			pin := hex.EncodeToString(digest[:])
			if tc.wrongPin {
				pin = strings.Repeat("0", 64)
			}
			if tc.wrongKey {
				lk = newKey()
			}
			scope := b.Scope
			if tc.wrongScope {
				scope = "192.168.2.0/24"
			}
			err := ValidateExpiredReplacement(b, b.Origin, scope, bundle, keyPEM(lk), pin, roots, now)
			if tc.want == "" {
				if err != nil {
					t.Fatal(err)
				}
			} else if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("want %q; got %v", tc.want, err)
			}
		})
	}
}
