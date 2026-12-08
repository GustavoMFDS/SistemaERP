package lanrotation

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"errors"
	"math/big"
	"reflect"
	"strings"
	"testing"
	"time"
)

func expiredFixtureLeaf(t *testing.T, host string, start, end time.Time, ca bool) []byte {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{host}, NotBefore: start, NotAfter: end, BasicConstraintsValid: true, IsCA: ca}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return der
}

func TestExpiredBaselinePolicy(t *testing.T) {
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	host := "esterium.home.arpa"
	expired := expiredFixtureLeaf(t, host, now.Add(-48*time.Hour), now.Add(-time.Hour), false)
	valid := expiredFixtureLeaf(t, host, now.Add(-time.Hour), now.Add(time.Hour), false)
	future := expiredFixtureLeaf(t, host, now.Add(time.Hour), now.Add(2*time.Hour), false)
	wrong := expiredFixtureLeaf(t, "other.home.arpa", now.Add(-48*time.Hour), now.Add(-time.Hour), false)
	ca := expiredFixtureLeaf(t, host, now.Add(-48*time.Hour), now.Add(-time.Hour), true)
	boundary := expiredFixtureLeaf(t, host, now.Add(-time.Hour), now, false)
	base := ExpiredBaseline{"Stopped", 1066, 11, "https://esterium.home.arpa:8443", 8443, "192.168.1.0/24", expired}
	for _, tc := range []struct {
		name            string
		change          func(*ExpiredBaseline)
		origin, scope   string
		zeroTime, allow bool
	}{
		{"approved", nil, "", "", false, true},
		{"expiry-boundary", func(b *ExpiredBaseline) { b.LeafDER = boundary }, "", "", false, true},
		{"running", func(b *ExpiredBaseline) { b.ServiceState = "Running" }, "", "", false, false},
		{"unknown-service-state", func(b *ExpiredBaseline) { b.ServiceState = "Start Pending" }, "", "", false, false},
		{"wrong-scm-code", func(b *ExpiredBaseline) { b.Win32ExitCode = 0 }, "", "", false, false},
		{"wrong-stage", func(b *ExpiredBaseline) { b.ServiceExitCode = 25 }, "", "", false, false},
		{"valid-leaf", func(b *ExpiredBaseline) { b.LeafDER = valid }, "", "", false, false},
		{"future-leaf", func(b *ExpiredBaseline) { b.LeafDER = future }, "", "", false, false},
		{"wrong-host", func(b *ExpiredBaseline) { b.LeafDER = wrong }, "", "", false, false},
		{"ca-not-leaf", func(b *ExpiredBaseline) { b.LeafDER = ca }, "", "", false, false},
		{"malformed-leaf", func(b *ExpiredBaseline) { b.LeafDER = []byte("bad") }, "", "", false, false},
		{"missing-leaf", func(b *ExpiredBaseline) { b.LeafDER = nil }, "", "", false, false},
		{"change-origin", nil, "https://other.home.arpa:8443", "", false, false},
		{"change-scope", nil, "", "192.168.2.0/24", false, false},
		{"wrong-port", func(b *ExpiredBaseline) { b.Port = 443 }, "", "", false, false},
		{"noncanonical-origin", func(b *ExpiredBaseline) { b.Origin += "?x=1" }, "", "", false, false},
		{"noncanonical-scope", func(b *ExpiredBaseline) { b.Scope = "192.168.1.5/24" }, "", "", false, false},
		{"public-scope", func(b *ExpiredBaseline) { b.Scope = "8.8.8.0/24" }, "", "", false, false},
		{"wide-scope", func(b *ExpiredBaseline) { b.Scope = "10.0.0.0/8" }, "", "", false, false},
		{"zero-time", nil, "", "", true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b := base
			if tc.change != nil {
				tc.change(&b)
			}
			origin, scope := tc.origin, tc.scope
			if origin == "" {
				origin = b.Origin
			}
			if scope == "" {
				scope = b.Scope
			}
			at := now
			if tc.zeroTime {
				at = time.Time{}
			}
			err := CheckExpiredBaseline(b, origin, scope, at)
			if (err == nil) != tc.allow {
				t.Fatalf("allow=%v, error=%v", tc.allow, err)
			}
		})
	}
}

type expiredFake struct {
	calls                                 []string
	fail                                  string
	restoreFail, verifyFail               bool
	cancel                                context.CancelFunc
	stopped, restored, journal, committed bool
}

func (f *expiredFake) PrepareExpired(context.Context) error {
	f.calls = append(f.calls, "prepare-expired")
	if f.fail == "prepare" {
		return errors.New("private synthetic detail")
	}
	f.stopped = true
	f.journal = true
	return nil
}
func (f *expiredFake) ExecuteExpired(_ context.Context, p Phase) error {
	f.calls = append(f.calls, string(p))
	if p == StartERP {
		f.stopped = false
	}
	if p == SwitchSCM && f.cancel != nil {
		f.cancel()
	}
	if f.fail == string(p) {
		return errors.New("private synthetic detail")
	}
	return nil
}
func (f *expiredFake) RestoreStopped(ctx context.Context) error {
	f.calls = append(f.calls, "restore-stopped")
	if ctx.Err() != nil || f.restoreFail {
		return errors.New("private synthetic detail")
	}
	f.stopped = true
	f.restored = true
	return nil
}
func (f *expiredFake) VerifyStopped(context.Context) error {
	f.calls = append(f.calls, "verify-stopped")
	if f.verifyFail || !f.stopped || !f.restored || !f.journal {
		return errors.New("private synthetic detail")
	}
	return nil
}
func (f *expiredFake) FinishExpired(context.Context) error {
	f.calls = append(f.calls, "finish")
	if f.fail == "finish" {
		return errors.New("private synthetic detail")
	}
	f.committed = true
	return nil
}
func (f *expiredFake) ReleaseExpired() { f.calls = append(f.calls, "release") }

func TestRecoverExpired(t *testing.T) {
	ctx := context.Background()
	phases := []string{"stop-erp", "switch-scm", "switch-receipt", "start-erp", "verify-readiness", "verify-pinned-terminal"}
	t.Run("commit-after-pinned-verification", func(t *testing.T) {
		f := &expiredFake{}
		out, err := RecoverExpired(ctx, ctx, f)
		want := append([]string{"prepare-expired"}, phases...)
		want = append(want, "finish", "release")
		if out != Committed || err != nil || !f.committed || f.stopped || !reflect.DeepEqual(f.calls, want) {
			t.Fatalf("out=%s err=%v calls=%v", out, err, f.calls)
		}
	})
	t.Run("prepare-refusal", func(t *testing.T) {
		f := &expiredFake{fail: "prepare"}
		out, err := RecoverExpired(ctx, ctx, f)
		if out != Refused || err == nil || !reflect.DeepEqual(f.calls, []string{"prepare-expired"}) || f.journal {
			t.Fatalf("out=%s err=%v calls=%v", out, err, f.calls)
		}
	})
	for _, phase := range append(phases, "finish") {
		t.Run("failure-"+phase, func(t *testing.T) {
			f := &expiredFake{fail: phase}
			out, err := RecoverExpired(ctx, ctx, f)
			if out != RecoveryRequired || err == nil || !f.restored || !f.stopped || !f.journal || f.committed || strings.Contains(err.Error(), "private synthetic detail") {
				t.Fatalf("out=%s err=%v calls=%v", out, err, f.calls)
			}
			if !reflect.DeepEqual(f.calls[len(f.calls)-3:], []string{"restore-stopped", "verify-stopped", "release"}) {
				t.Fatalf("wrong recovery order: %v", f.calls)
			}
		})
	}
	t.Run("restoration-incomplete", func(t *testing.T) {
		f := &expiredFake{fail: "switch-scm", restoreFail: true}
		out, err := RecoverExpired(ctx, ctx, f)
		if out != RecoveryRequired || err == nil || f.restored || !f.journal || !strings.Contains(err.Error(), "restoration incomplete") {
			t.Fatalf("out=%s err=%v", out, err)
		}
	})
	t.Run("stopped-state-unverified", func(t *testing.T) {
		f := &expiredFake{fail: "start-erp", verifyFail: true}
		out, err := RecoverExpired(ctx, ctx, f)
		if out != RecoveryRequired || err == nil || !f.journal || !strings.Contains(err.Error(), "stopped state unverified") {
			t.Fatalf("out=%s err=%v", out, err)
		}
	})
	t.Run("cancelled-apply", func(t *testing.T) {
		apply, cancel := context.WithCancel(ctx)
		defer cancel()
		f := &expiredFake{cancel: cancel}
		out, err := RecoverExpired(apply, ctx, f)
		if out != RecoveryRequired || err == nil || !f.stopped || !f.restored || !f.journal {
			t.Fatalf("out=%s err=%v calls=%v", out, err, f.calls)
		}
	})
	t.Run("cancelled-recovery-refused-before-prepare", func(t *testing.T) {
		recovery, cancel := context.WithCancel(ctx)
		cancel()
		f := &expiredFake{}
		out, err := RecoverExpired(ctx, recovery, f)
		if out != Refused || err == nil || len(f.calls) != 0 {
			t.Fatalf("out=%s err=%v calls=%v", out, err, f.calls)
		}
	})
}
