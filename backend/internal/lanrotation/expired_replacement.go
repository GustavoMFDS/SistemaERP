package lanrotation

import (
	"crypto/tls"
	"crypto/x509"
	"errors"
	"net/url"
	"time"
)

// ValidateExpiredReplacement extends the existing TLS preflight only for the
// corrective mode. A currently valid chain is insufficient if the proposed
// leaf outlives every trusted issuer path. No certificate or key is persisted.
// Independent root-file pinning, Windows trust, revocation and OS admission
// remain the responsibility of the signed maintenance adapter.
func ValidateExpiredReplacement(b ExpiredBaseline, origin, scope string, certPEM, keyPEM []byte, leafPin string, roots *x509.CertPool, now time.Time) error {
	if err := CheckExpiredBaseline(b, origin, scope, now); err != nil {
		return err
	}
	return ValidateIssuerLifetime(origin, b.Port, certPEM, keyPEM, leafPin, roots, now)
}

// ValidateIssuerLifetime is an offline preflight of the proposed identity only.
// It does not authenticate the stopped Windows service baseline or authorize Apply.
func ValidateIssuerLifetime(origin string, port int, certPEM, keyPEM []byte, leafPin string, roots *x509.CertPool, now time.Time) error {
	if err := Validate(origin, port, certPEM, keyPEM, leafPin, roots, now); err != nil {
		return err
	}
	pair, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil || len(pair.Certificate) == 0 {
		return errors.New("replacement TLS pair unavailable")
	}
	leaf, err := x509.ParseCertificate(pair.Certificate[0])
	if err != nil {
		return errors.New("replacement leaf unavailable")
	}
	u, err := url.Parse(origin)
	if err != nil {
		return errors.New("replacement origin invalid")
	}
	intermediates := x509.NewCertPool()
	for _, der := range pair.Certificate[1:] {
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			return errors.New("replacement intermediate invalid")
		}
		intermediates.AddCert(cert)
	}
	chains, err := leaf.Verify(x509.VerifyOptions{
		DNSName: u.Hostname(), Roots: roots, Intermediates: intermediates,
		CurrentTime: now, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	})
	if err != nil {
		return errors.New("replacement chain verification failed")
	}
	for _, chain := range chains {
		// Reject a directly trusted leaf: recovery requires an issuer chain.
		if len(chain) < 2 {
			continue
		}
		coversLifetime := true
		for _, issuer := range chain[1:] {
			if !issuer.IsCA || issuer.NotBefore.After(leaf.NotBefore) || issuer.NotAfter.Before(leaf.NotAfter) {
				coversLifetime = false
				break
			}
		}
		if coversLifetime {
			return nil
		}
	}
	return errors.New("replacement leaf outlives approved issuer chain, predates issuer validity or lacks CA path")
}
