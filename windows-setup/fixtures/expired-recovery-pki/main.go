// Disposable CI fixture only. Never use this ephemeral CA for a real store.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"time"
)

type fixture struct {
	Root, Good, Revoked, CRL []byte
	GoodKey, RevokedKey      []byte
}

func generateFixture(host, crlURL string, now time.Time) (fixture, error) {
	var f fixture
	rootKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return f, err
	}
	root := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Esterium disposable CI CRL root"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(72 * time.Hour), BasicConstraintsValid: true, IsCA: true, KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageCRLSign, MaxPathLen: 0, MaxPathLenZero: true}
	f.Root, err = x509.CreateCertificate(rand.Reader, root, root, &rootKey.PublicKey, rootKey)
	if err != nil {
		return f, err
	}
	root, err = x509.ParseCertificate(f.Root)
	if err != nil {
		return f, err
	}
	issue := func(serial int64) ([]byte, []byte, error) {
		key, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if e != nil {
			return nil, nil, e
		}
		leaf := &x509.Certificate{SerialNumber: big.NewInt(serial), Subject: pkix.Name{CommonName: host}, DNSNames: []string{host}, NotBefore: now.Add(-time.Minute * 5), NotAfter: now.Add(24 * time.Hour), BasicConstraintsValid: true, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, CRLDistributionPoints: []string{crlURL}}
		der, e := x509.CreateCertificate(rand.Reader, leaf, root, &key.PublicKey, rootKey)
		if e != nil {
			return nil, nil, e
		}
		pk, e := x509.MarshalPKCS8PrivateKey(key)
		return der, pk, e
	}
	f.Good, f.GoodKey, err = issue(2)
	if err != nil {
		return f, err
	}
	f.Revoked, f.RevokedKey, err = issue(3)
	if err != nil {
		return f, err
	}
	f.CRL, err = x509.CreateRevocationList(rand.Reader, &x509.RevocationList{Number: big.NewInt(1), ThisUpdate: now.Add(-5 * time.Minute), NextUpdate: now.Add(24 * time.Hour), RevokedCertificateEntries: []x509.RevocationListEntry{{SerialNumber: big.NewInt(3), RevocationTime: now.Add(-time.Minute), ReasonCode: 1}}}, root, rootKey)
	return f, err
}

func writeNew(dir, name string, data []byte) error {
	f, err := os.OpenFile(filepath.Join(dir, name), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	if _, err = f.Write(data); err != nil {
		f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

func writeFixture(dir, host, url string, f fixture) error {
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return errors.New("fixture directory must already exist and be protected")
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 0 {
		return errors.New("fixture directory must be empty")
	}
	pemBytes := func(kind string, b []byte) []byte { return pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: b}) }
	rootPEM := pemBytes("CERTIFICATE", f.Root)
	for _, x := range []struct {
		name string
		data []byte
	}{
		{"root.cer", f.Root}, {"root.pem", rootPEM}, {"good.pem", pemBytes("CERTIFICATE", f.Good)}, {"good.key", pemBytes("PRIVATE KEY", f.GoodKey)}, {"revoked.pem", pemBytes("CERTIFICATE", f.Revoked)}, {"revoked.key", pemBytes("PRIVATE KEY", f.RevokedKey)}, {"issuer.crl", f.CRL},
	} {
		if err := writeNew(dir, x.name, x.data); err != nil {
			return err
		}
	}
	digest := func(b []byte) string { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }
	ready, err := json.Marshal(map[string]string{"host": host, "crlURL": url, "rootFileSHA256": digest(rootPEM), "goodLeafSHA256": digest(f.Good), "revokedLeafSHA256": digest(f.Revoked), "rootDERSHA256": digest(f.Root)})
	if err != nil {
		return err
	}
	return writeNew(dir, "ready.json", ready)
}

func run() error {
	dir := flag.String("dir", "", "precreated empty protected disposable directory")
	host := flag.String("host", "", "disposable CI DNS name")
	flag.Parse()
	if runtime.GOOS != "windows" || os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" || os.Getenv("ESTERIUM_FULL_INSTALL_DISPOSABLE_CI") != "1" {
		return errors.New("hosted disposable Windows CI only")
	}
	if *host != "esterium-ci.home.arpa" || !filepath.IsAbs(*dir) || flag.NArg() != 0 {
		return errors.New("invalid fixture arguments")
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer ln.Close()
	url := "http://" + ln.Addr().String() + "/issuer.crl"
	f, err := generateFixture(*host, url, time.Now().UTC())
	if err != nil {
		return err
	}
	defer clear(f.GoodKey)
	defer clear(f.RevokedKey)
	mux := http.NewServeMux()
	mux.HandleFunc("/issuer.crl", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/issuer.crl" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/pkix-crl")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(f.CRL)
	})
	if err := writeFixture(*dir, *host, url, f); err != nil {
		return err
	}
	clear(f.GoodKey)
	clear(f.RevokedKey)
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 10 * time.Second, IdleTimeout: 15 * time.Second}
	return srv.Serve(ln)
}
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "Disposable CRL fixture refused or stopped")
		os.Exit(1)
	}
}
