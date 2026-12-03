package backuptransportreview

// Characterization only. This test does not authorize pgx for maintenance.
// No socket, real database, credential, or production connection is used.
import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgproto3"
)

func fixtureCert(t *testing.T, name string) (tls.Certificate, string) {
	t.Helper()
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: name},
		DNSNames: []string{name}, NotBefore: time.Now().Add(-time.Hour),
		NotAfter: time.Now().Add(time.Hour), IsCA: true, BasicConstraintsValid: true,
		KeyUsage:    x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, pub, key)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "fixture-ca.pem")
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0600); err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, path
}

func TestPinnedPGXAuthenticationCharacterization(t *testing.T) {
	// Isolate libpq-style environment; restore after the test.
	for _, e := range os.Environ() {
		k, _, _ := strings.Cut(e, "=")
		if strings.HasPrefix(strings.ToUpper(k), "PG") {
			t.Setenv(k, "")
			if err := os.Unsetenv(k); err != nil {
				t.Fatal(err)
			}
		}
	}
	cert, ca := fixtureCert(t, "localhost")
	_, otherCA := fixtureCert(t, "localhost")
	for _, tc := range []struct {
		name, host, root string
		accept           bool
	}{
		{"verified_TLS_no_SCRAM", "localhost", ca, true},
		{"untrusted_CA", "localhost", otherCA, false},
		{"wrong_hostname", "invalid.example", ca, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			q := url.Values{
				"sslmode": {"verify-full"}, "sslrootcert": {tc.root},
				"channel_binding": {"require"}, "passfile": {filepath.Join(t.TempDir(), "absent")},
				"connect_timeout": {"2"},
			}
			u := url.URL{Scheme: "postgres", User: url.User("synthetic_fixture"), Host: tc.host + ":5432", Path: "/nonexistent_fixture", RawQuery: q.Encode()}
			cfg, err := pgconn.ParseConfig(u.String())
			if err != nil {
				t.Fatal("fixture config rejected")
			}
			if cfg.Password != "" || cfg.TLSConfig == nil || cfg.TLSConfig.InsecureSkipVerify || len(cfg.Fallbacks) != 0 {
				t.Fatal("fixture config is not isolated")
			}
			cfg.LookupFunc = func(context.Context, string) ([]string, error) { return []string{"127.0.0.1"}, nil }
			done := make(chan error, 1)
			var dialed bool
			cfg.DialFunc = func(context.Context, string, string) (net.Conn, error) {
				if dialed {
					return nil, errors.New("unexpected second dial")
				}
				dialed = true
				client, server := net.Pipe()
				go func() {
					defer server.Close()
					_ = server.SetDeadline(time.Now().Add(4 * time.Second))
					backend := pgproto3.NewBackend(server, server)
					msg, err := backend.ReceiveStartupMessage()
					if err != nil {
						done <- err
						return
					}
					if _, ok := msg.(*pgproto3.SSLRequest); !ok {
						done <- errors.New("expected SSL negotiation")
						return
					}
					if _, err = server.Write([]byte{'S'}); err != nil {
						done <- err
						return
					}
					secure := tls.Server(server, &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12})
					if err = secure.Handshake(); err != nil {
						done <- err
						return
					}
					backend = pgproto3.NewBackend(secure, secure)
					msg, err = backend.ReceiveStartupMessage()
					if err != nil {
						done <- err
						return
					}
					if _, ok := msg.(*pgproto3.StartupMessage); !ok {
						done <- errors.New("expected startup message")
						return
					}
					// Characterize the no-auth branch, without asking for any secret.
					backend.Send(&pgproto3.AuthenticationOk{})
					backend.Send(&pgproto3.ReadyForQuery{TxStatus: 'I'})
					if err = backend.Flush(); err != nil {
						done <- err
						return
					}
					_, err = backend.Receive()
					done <- err
				}()
				return client, nil
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			conn, err := pgconn.ConnectConfig(ctx, cfg)
			accepted := err == nil
			if conn != nil {
				_ = conn.Close(ctx)
			}
			if !dialed {
				t.Fatal("fixture not exercised")
			}
			select {
			case <-done:
			case <-ctx.Done():
				t.Fatal("fixture did not finish")
			}
			if accepted != tc.accept {
				t.Fatalf("observed acceptance=%v; expected characterization=%v", accepted, tc.accept)
			}
			if accepted {
				t.Log("Observed verified TLS connection accepted without SCRAM despite channel_binding=require; NOT a security admission")
			}
		})
	}
}
