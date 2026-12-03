//go:build windows

package backuptransportreview

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgproto3"
)

// Local opt-in characterization only; never connects to an installed database.
// The test owns the ephemeral loopback listener and uses no credential.
func TestNativeClientRejectsUnapprovedAuthentication(t *testing.T) {
	if os.Getenv("ESTERIUM_NATIVE_TRANSPORT_REVIEW") != "1" {
		t.Skip("explicit local review only")
	}
	exe := filepath.Join(os.Getenv("ProgramFiles"), "PostgreSQL", "16", "bin", "psql.exe")
	if archive := os.Getenv("ESTERIUM_NATIVE_TRANSPORT_ZIP"); archive != "" {
		exe = stagePinnedNativeClient(t, archive)
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		version := exec.CommandContext(ctx, exe, "--version")
		version.Dir = filepath.Dir(exe)
		version.Env = []string{"SystemRoot=" + os.Getenv("SystemRoot"), "PATH=" + filepath.Dir(exe) + ";" + filepath.Join(os.Getenv("SystemRoot"), "System32")}
		out, err := version.CombinedOutput()
		if err != nil || !strings.HasPrefix(strings.TrimSpace(string(out)), "psql (PostgreSQL) 16.15") {
			t.Fatal("pinned executable version mismatch")
		}
		t.Log(strings.TrimSpace(string(out)))
	}
	cert, ca := fixtureCert(t, "localhost")
	_, unrelated := fixtureCert(t, "localhost")
	for _, tc := range []struct {
		name, host, root string
		auth             pgproto3.BackendMessage
		expected         string
		tlsOK            bool
	}{
		{"no_auth", "localhost", ca, &pgproto3.AuthenticationOk{}, "authentication", true},
		{"cleartext", "localhost", ca, &pgproto3.AuthenticationCleartextPassword{}, "authentication", true},
		{"md5", "localhost", ca, &pgproto3.AuthenticationMD5Password{Salt: [4]byte{1, 2, 3, 4}}, "authentication", true},
		{"wrong_ca", "localhost", unrelated, nil, "certificate", false},
		{"wrong_hostname", "invalid.example", ca, nil, "certificate", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if err != nil {
				t.Fatal(err)
			}
			defer l.Close()
			_ = l.SetDeadline(time.Now().Add(6 * time.Second))
			done := make(chan error, 1)
			go func() {
				c, e := l.AcceptTCP()
				if e != nil {
					done <- e
					return
				}
				defer c.Close()
				_ = c.SetDeadline(time.Now().Add(6 * time.Second))
				b := pgproto3.NewBackend(c, c)
				m, e := b.ReceiveStartupMessage()
				if e != nil {
					done <- e
					return
				}
				if _, ok := m.(*pgproto3.SSLRequest); !ok {
					done <- errors.New("not an SSL request")
					return
				}
				if _, e = c.Write([]byte{'S'}); e != nil {
					done <- e
					return
				}
				secure := tls.Server(c, &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12})
				if e = secure.Handshake(); e != nil {
					if !tc.tlsOK {
						done <- nil
					} else {
						done <- e
					}
					return
				}
				b = pgproto3.NewBackend(secure, secure)
				m, e = b.ReceiveStartupMessage()
				if !tc.tlsOK {
					if e == nil {
						done <- errors.New("startup reached server despite invalid certificate")
					} else {
						done <- nil
					}
					return
				}
				if e != nil {
					done <- e
					return
				}
				startup, ok := m.(*pgproto3.StartupMessage)
				if !ok || startup.Parameters["user"] != "synthetic_fixture" || startup.Parameters["database"] != "nonexistent_fixture" {
					done <- errors.New("unexpected startup identity")
					return
				}
				b.Send(tc.auth)
				if tc.name == "no_auth" {
					b.Send(&pgproto3.ReadyForQuery{TxStatus: 'I'})
				}
				if e = b.Flush(); e != nil {
					done <- e
					return
				}
				// No authentication response or SQL is permitted after the rejected challenge.
				var v [1]byte
				n, e := secure.Read(v[:])
				if n != 0 {
					done <- errors.New("client sent bytes after disallowed authentication")
					return
				}
				if e == nil {
					done <- errors.New("unexpected empty read")
					return
				}
				if ne, ok := e.(net.Error); ok && ne.Timeout() {
					done <- errors.New("client failed to close")
					return
				}
				if !errors.Is(e, io.EOF) && !errors.Is(e, net.ErrClosed) {
					// Windows may reset the TCP socket on close; no response bytes observed.
					if _, ok := e.(*net.OpError); !ok {
						done <- e
						return
					}
				}
				done <- nil
			}()
			q := url.Values{"hostaddr": {"127.0.0.1"}, "sslmode": {"verify-full"}, "sslrootcert": {tc.root}, "gssencmode": {"disable"}, "require_auth": {"scram-sha-256"}, "passfile": {filepath.Join(t.TempDir(), "absent")}, "connect_timeout": {"3"}}
			u := url.URL{Scheme: "postgres", User: url.User("synthetic_fixture"), Host: net.JoinHostPort(tc.host, strings.Split(l.Addr().String(), ":")[1]), Path: "/nonexistent_fixture", RawQuery: q.Encode()}
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, exe, "-X", "-w", "-d", u.String(), "-c", "SELECT 1")
			cmd.Dir = filepath.Dir(exe)
			for _, e := range os.Environ() {
				key, _, _ := strings.Cut(e, "=")
				key = strings.ToUpper(key)
				if strings.HasPrefix(key, "PG") || strings.HasPrefix(key, "PSQL") || key == "SSLKEYLOGFILE" || key == "PATH" {
					continue
				}
				cmd.Env = append(cmd.Env, e)
			}
			cmd.Env = append(cmd.Env, "LC_ALL=C", "PATH="+filepath.Dir(exe)+";"+filepath.Join(os.Getenv("SystemRoot"), "System32"))
			out, e := cmd.CombinedOutput()
			var exit *exec.ExitError
			if !errors.As(e, &exit) || exit.ExitCode() != 2 || ctx.Err() != nil {
				t.Fatal("expected timely connection refusal")
			}
			if !strings.Contains(strings.ToLower(string(out)), tc.expected) {
				t.Fatalf("unexpected synthetic client error: %s", out)
			}
			select {
			case e := <-done:
				if e != nil {
					t.Fatal(e)
				}
			case <-ctx.Done():
				t.Fatal("fixture did not finish")
			}
			t.Log("refused by native client:", strings.TrimSpace(string(out)))
		})
	}
}
