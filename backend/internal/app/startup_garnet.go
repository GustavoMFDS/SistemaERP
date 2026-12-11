package app

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"strings"
	"time"

	"github.com/redis/go-redis/v9"
)

// installedLocalStartup applies the same scope to runtime and dependency preflight.
func installedLocalStartup(goos string, prodLike bool, webDir, migrationDir string) bool {
	return goos == "windows" && prodLike &&
		strings.TrimSpace(webDir) != "" && strings.TrimSpace(migrationDir) != ""
}

// configureInstalledLocalRedisTransport shares the installed local runtime
// policy with preflight. No retry or deadline changes are made here.
func configureInstalledLocalRedisTransport(localStartup bool, opts *redis.Options) bool {
	if !localStartup || opts == nil || !localRedisStartup(opts.Network, opts.Addr) {
		return false
	}
	opts.ContextTimeoutEnabled = true
	configureLocalRedisStartupDialer(opts)
	configureLocalGarnetTransport(opts)
	return true
}

// go-redis's default TLS dialer does not pass the request context into
// tls.DialWithDialer. Preserve the configured certificate, hostname, TLS
// policy and dial timeout, but propagate cancellation for local Windows
// startup and subsequent requests. Never replace an explicit custom dialer.
func configureLocalRedisStartupDialer(opts *redis.Options) {
	if opts.TLSConfig == nil || opts.Dialer != nil {
		return
	}
	timeout := opts.DialTimeout
	if timeout == 0 {
		timeout = 5 * time.Second
	}
	dialer := &tls.Dialer{
		NetDialer: &net.Dialer{Timeout: timeout, KeepAlive: 5 * time.Minute},
		Config:    opts.TLSConfig,
	}
	opts.Dialer = dialer.DialContext
}

// configureLocalGarnetTransport is called by installed Windows production
// startup and preflight. Limit the local TLS transport, not callers.
// Multiple simultaneous connections reproduced a persistent Garnet stall
// in the native 16-worker contract; one connection passed with the same
// deadlines, authentication and durable AOF settings.
func configureLocalGarnetTransport(opts *redis.Options) {
	if opts == nil || opts.TLSConfig == nil || !localRedisStartup(opts.Network, opts.Addr) {
		return
	}
	opts.PoolSize = 1
	opts.MaxActiveConns = 1
}

// Only fixed categories are logged; no raw errors, addresses, credentials,
// certificate names or Redis responses enter this diagnostic.
func redisStartupPingFailureKind(err error) string {
	if errors.Is(err, context.Canceled) {
		return "canceled"
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return "deadline"
	}
	var cert *tls.CertificateVerificationError
	if errors.As(err, &cert) {
		return "certificate-validation"
	}
	var response redis.Error
	if errors.As(err, &response) {
		return "redis-response"
	}
	var header tls.RecordHeaderError
	if errors.As(err, &header) {
		return "tls-protocol"
	}
	if startupPingTransient(err, false) {
		return "transport-transient"
	}
	return "other"
}
