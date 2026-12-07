package lanrotation

import (
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"net"
	"net/url"
	"strconv"
	"time"
)

// ExpiredBaseline is a sanitized observation made by the maintenance adapter.
// The adapter must independently authenticate its sources and re-read them
// under the exclusive maintenance lock. This policy is not an OS admission gate.
type ExpiredBaseline struct {
	ServiceState                   string
	Win32ExitCode, ServiceExitCode uint32
	Origin                         string
	Port                           int
	Scope                          string
	LeafDER                        []byte
}

// CheckExpiredBaseline permits only same-origin, same-scope recovery of the
// specific stopped TLS-failure state. It does not establish package, ACL,
// journal, certificate-key or OS identity trust.
func CheckExpiredBaseline(b ExpiredBaseline, proposedOrigin, proposedScope string, now time.Time) error {
	if b.ServiceState != "Stopped" || b.Win32ExitCode != 1066 || b.ServiceExitCode != 11 {
		return errors.New("expired recovery requires stopped TLS-failure baseline")
	}
	if now.IsZero() || b.Origin != proposedOrigin || b.Scope != proposedScope {
		return errors.New("expired recovery requires unchanged origin and scope")
	}
	u, err := url.Parse(b.Origin)
	if err != nil || u.Scheme != "https" || !validDNSName(u.Hostname()) || b.Port < 1 || b.Port > 65535 {
		return errors.New("invalid recovery origin")
	}
	want := "https://" + u.Hostname()
	if b.Port != 443 {
		want += ":" + strconv.Itoa(b.Port)
	}
	if b.Origin != want {
		return errors.New("noncanonical recovery origin")
	}
	ip, network, err := net.ParseCIDR(b.Scope)
	if err != nil || ip.To4() == nil || network.String() != b.Scope || !ip.Equal(network.IP) {
		return errors.New("invalid recovery network scope")
	}
	ones, bits := network.Mask.Size()
	if bits != 32 || ones < 16 || ones > 32 || !ip.IsPrivate() {
		return errors.New("invalid private recovery scope")
	}
	leaf, err := x509.ParseCertificate(b.LeafDER)
	if err != nil || leaf.IsCA || leaf.VerifyHostname(u.Hostname()) != nil ||
		!leaf.NotAfter.After(leaf.NotBefore) || now.Before(leaf.NotAfter) {
		return errors.New("installed matching leaf is not demonstrably expired")
	}
	return nil
}

// VerifyPinnedTerminal is a distinct step from service readiness.
const VerifyPinnedTerminal Phase = "verify-pinned-terminal"

// ExpiredAdapter is deliberately separate from Adapter: a stopped installation
// with expired TLS has no functional original readiness to roll back to.
// PrepareExpired must verify all independent approvals, package and filesystem
// trust, DNS, new identity, baseline and no pending journal, acquire exclusive
// maintenance ownership, repeat admission under lock and persist a protected
// durable snapshot. ExecuteExpired journals intent before each mutation.
// Only TLS paths and coordinated receipt metadata may change.
// RestoreStopped must stop ERP, restore original managed state idempotently,
// and preserve the pending journal. VerifyStopped must prove exact restored
// configuration and stopped state; neither may restart expired HTTPS.
// FinishExpired commits atomically only after readiness and pinned verification.
// ReleaseExpired releases the lock without deleting recovery evidence.
// This interface has no Windows implementation in this source increment.
type ExpiredAdapter interface {
	PrepareExpired(context.Context) error
	ExecuteExpired(context.Context, Phase) error
	RestoreStopped(context.Context) error
	VerifyStopped(context.Context) error
	FinishExpired(context.Context) error
	ReleaseExpired()
}

// RecoverExpired coordinates the explicitly selected corrective mode. It never
// reports RolledBack: even exact restoration leaves the original service
// unavailable. The caller owns a separately bounded recovery context.
func RecoverExpired(ctx, recovery context.Context, a ExpiredAdapter) (Outcome, error) {
	if ctx == nil || recovery == nil || a == nil || ctx.Err() != nil || recovery.Err() != nil {
		return Refused, errors.New("expired recovery requires active contexts")
	}
	if err := a.PrepareExpired(ctx); err != nil {
		return Refused, errors.New("expired recovery preparation refused")
	}
	defer a.ReleaseExpired()
	rollback := func(stage string) (Outcome, error) {
		if err := a.RestoreStopped(recovery); err != nil {
			return RecoveryRequired, fmt.Errorf("expired recovery failed at %s; restoration incomplete", stage)
		}
		if err := a.VerifyStopped(recovery); err != nil {
			return RecoveryRequired, fmt.Errorf("expired recovery failed at %s; original stopped state unverified", stage)
		}
		return RecoveryRequired, fmt.Errorf("expired recovery failed at %s; original stopped configuration restored; HTTPS unavailable", stage)
	}
	for _, phase := range []Phase{StopERP, SwitchSCM, SwitchReceipt, StartERP, VerifyReadiness, VerifyPinnedTerminal} {
		if ctx.Err() != nil {
			return rollback("cancelled")
		}
		if err := a.ExecuteExpired(ctx, phase); err != nil {
			return rollback(string(phase))
		}
	}
	if ctx.Err() != nil {
		return rollback("cancelled")
	}
	if err := a.FinishExpired(ctx); err != nil {
		return rollback("commit")
	}
	return Committed, nil
}
