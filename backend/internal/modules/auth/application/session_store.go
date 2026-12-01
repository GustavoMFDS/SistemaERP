package application

import (
	"context"
	"errors"
	"math"
	"time"
	"unicode/utf8"
)

// SessionScope identifies one authenticated browser/device session and its
// current tenant generation. It intentionally excludes the rotating refresh ID.
type SessionScope struct {
	FamilyID   string
	UserID     string
	TenantID   string
	Generation uint64
}

// SessionState is the exact compare-and-transition value. RefreshID is a
// random JWT JTI, never a raw credential. A family ID must never be reused.
type SessionState struct {
	SessionScope
	RefreshID string
}

// SessionStore is a separate, not-yet-wired authentication port.
// A false result means no matching active state; errors must fail closed.
// Transition and Revoke compare the entire state atomically.
type SessionStore interface {
	Create(context.Context, SessionState, time.Duration) (bool, error)
	Active(context.Context, SessionScope) (bool, error)
	Transition(context.Context, SessionState, SessionState, time.Duration) (bool, error)
	Revoke(context.Context, SessionState) (bool, error)
}

var ErrInvalidSessionState = errors.New("invalid session state")

func (s SessionScope) Valid() bool {
	return validSessionID(s.FamilyID) && validSessionID(s.UserID) && validSessionID(s.TenantID) && s.Generation > 0
}

func (s SessionState) Valid() bool {
	return s.SessionScope.Valid() && validSessionID(s.RefreshID)
}

// Whole-second positive TTL avoids divergent rounding between stores.
func ValidSessionTTL(ttl time.Duration) bool {
	return ttl >= time.Second && ttl%time.Second == 0
}

// A refresh preserves scope; a switch advances exactly one generation and
// changes tenant. Both replace the refresh ID and preserve family and user.
func ValidSessionTransition(old, next SessionState) bool {
	if !old.Valid() || !next.Valid() || old.FamilyID != next.FamilyID ||
		old.UserID != next.UserID || old.RefreshID == next.RefreshID {
		return false
	}
	if old.TenantID == next.TenantID {
		return old.Generation == next.Generation
	}
	return old.Generation < math.MaxUint64 && next.Generation == old.Generation+1
}

func validSessionID(id string) bool { return id != "" && utf8.ValidString(id) }
