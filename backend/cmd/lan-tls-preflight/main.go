// Command lan-tls-preflight checks a proposed local HTTPS identity without
// changing any operating system resource. Inputs must be protected by the
// calling maintenance adapter; this command never logs their contents.
package main

import (
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/example/sistemaemgo/internal/lanrotation"
)

func readInput(path string) ([]byte, error) {
	const limit = 1024 * 1024
	if !filepath.IsAbs(path) {
		return nil, errors.New("absolute input path required")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, errors.New("input unavailable")
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > limit || info.Size() == 0 {
		return nil, errors.New("invalid input file")
	}
	b, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil || len(b) > limit || len(b) == 0 {
		return nil, errors.New("invalid input size")
	}
	return b, nil
}

func run(args []string, now time.Time) error {
	fs := flag.NewFlagSet("lan-tls-preflight", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	origin := fs.String("origin", "", "")
	port := fs.Int("port", 0, "")
	cert := fs.String("cert-file", "", "")
	key := fs.String("key-file", "", "")
	root := fs.String("root-file", "", "")
	leafPin := fs.String("leaf-sha256", "", "")
	rootPin := fs.String("root-file-sha256", "", "")
	requireIssuerLifetime := fs.Bool("require-issuer-lifetime", false, "require a trusted issuer chain covering the full leaf validity")
	oldCert := fs.String("expired-baseline-cert-file", "", "")
	oldKey := fs.String("expired-baseline-key-file", "", "")
	oldLeafPin := fs.String("expired-baseline-leaf-sha256", "", "")
	oldRoot := fs.String("expired-baseline-root-file", "", "")
	oldRootPin := fs.String("expired-baseline-root-file-sha256", "", "")
	scope := fs.String("expired-baseline-scope", "", "")
	state := fs.String("expired-baseline-service-state", "", "")
	win32 := fs.Uint("expired-baseline-win32-exit", 0, "")
	service := fs.Uint("expired-baseline-service-exit", 0, "")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 {
		return errors.New("invalid parameters")
	}
	if *oldCert != "" || *oldKey != "" || *oldLeafPin != "" || *oldRoot != "" || *oldRootPin != "" || *scope != "" || *state != "" || *win32 != 0 || *service != 0 {
		if !*requireIssuerLifetime || *oldCert == "" || *oldKey == "" || *oldLeafPin == "" || *oldRoot == "" || *oldRootPin == "" || *win32 > 0xffffffff || *service > 0xffffffff {
			return errors.New("incomplete expired baseline evidence")
		}
		oldBytes, err := readInput(*oldCert)
		if err != nil {
			return err
		}
		oldKeyBytes, err := readInput(*oldKey)
		if err != nil {
			return err
		}
		defer clear(oldKeyBytes)
		pair, err := tls.X509KeyPair(oldBytes, oldKeyBytes)
		if err != nil || len(pair.Certificate) == 0 {
			return errors.New("invalid installed TLS certificate/key pair")
		}
		baseline := lanrotation.ExpiredBaseline{ServiceState: *state, Win32ExitCode: uint32(*win32), ServiceExitCode: uint32(*service), Origin: *origin, Port: *port, Scope: *scope, LeafDER: pair.Certificate[0]}
		if err := lanrotation.CheckExpiredBaseline(baseline, *origin, *scope, now); err != nil {
			return err
		}
		oldRootBytes, err := readInput(*oldRoot)
		if err != nil {
			return err
		}
		oldHash := sha256.Sum256(oldRootBytes)
		if !strings.EqualFold(hex.EncodeToString(oldHash[:]), *oldRootPin) {
			return errors.New("approved historical root file pin mismatch")
		}
		oldRoots := x509.NewCertPool()
		if !oldRoots.AppendCertsFromPEM(oldRootBytes) {
			return errors.New("invalid approved historical root PEM")
		}
		leaf, err := x509.ParseCertificate(pair.Certificate[0])
		if err != nil {
			return errors.New("invalid historical leaf")
		}
		// Historical verification establishes provenance, not current trust
		// or historical revocation status. Only the expired pair uses this
		// evaluation instant; the replacement is checked at actual now.
		historicalTime := leaf.NotAfter.Add(-time.Nanosecond)
		if err := lanrotation.Validate(*origin, *port, oldBytes, oldKeyBytes, *oldLeafPin, oldRoots, historicalTime); err != nil {
			return errors.New("historical installed TLS identity verification failed")
		}
	}
	rootBytes, err := readInput(*root)
	if err != nil {
		return err
	}
	hash := sha256.Sum256(rootBytes)
	if !strings.EqualFold(hex.EncodeToString(hash[:]), *rootPin) {
		return errors.New("approved root file pin mismatch")
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(rootBytes) {
		return errors.New("invalid approved root PEM")
	}
	certBytes, err := readInput(*cert)
	if err != nil {
		return err
	}
	keyBytes, err := readInput(*key)
	if err != nil {
		return err
	}
	defer clear(keyBytes)
	if *requireIssuerLifetime {
		return lanrotation.ValidateIssuerLifetime(*origin, *port, certBytes, keyBytes, *leafPin, roots, now)
	}
	return lanrotation.Validate(*origin, *port, certBytes, keyBytes, *leafPin, roots, now)
}

func main() {
	if err := run(os.Args[1:], time.Now()); err != nil {
		fmt.Fprintln(os.Stderr, "REFUSED: proposed LAN HTTPS identity failed preflight")
		os.Exit(1)
	}
	fmt.Println("PASS: proposed LAN HTTPS identity verified offline")
}
