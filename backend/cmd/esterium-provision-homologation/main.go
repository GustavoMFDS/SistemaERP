package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/example/sistemaemgo/internal/homologation"
	"github.com/jackc/pgx/v5/pgxpool"
)

var emitCIDiagnostic bool

func main() {
	if err := run(); err != nil {
		if emitCIDiagnostic {
			fmt.Fprintln(os.Stdout, "CI-DIAGNOSTIC: "+homologation.SanitizedDiagnosticCode(err))
		}
		fmt.Fprintln(os.Stderr, failureLabel(err))
		os.Exit(1)
	}
}

func run() error {
	databaseURLFile := flag.String("database-url-file", "", "local protected PostgreSQL URL file")
	actionValue := flag.String("action", "plan", "plan, provision, suspend, activate, or revoke")
	apply := flag.Bool("apply", false, "allow the explicitly confirmed homologation operation")
	confirmation := flag.String("confirm", "", "required confirmation phrase for mutations")
	passwordStdin := flag.Bool("password-stdin", false, "read two new synthetic account passwords from stdin")
	allowInsecureCI := flag.Bool("allow-insecure-ci", false, "allow non-TLS only in this disposable GitHub-hosted CI job")
	ciDiagnostics := flag.Bool("ci-diagnostics", false, "emit a fixed precondition category for a guarded CI PLAN")
	flag.Parse()
	if flag.NArg() != 0 {
		return homologation.ErrUnsafeState
	}
	action := homologation.Action(*actionValue)
	if *ciDiagnostics {
		if action != homologation.ActionPlan || *apply || *confirmation != "" ||
			os.Getenv("APP_ENV") != "homologation" || os.Getenv("ESTERIUM_HOMOLOGATION_FIXTURES") != "1" ||
			os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" ||
			os.Getenv("ESTERIUM_HOMOLOGATION_DISPOSABLE_CI") != "1" {
			return homologation.ErrUnsafeState
		}
		emitCIDiagnostic = true
	}
	if err := homologation.ValidateExecution(
		os.Getenv("APP_ENV"), os.Getenv("ESTERIUM_HOMOLOGATION_FIXTURES"), action, *apply, *confirmation,
		*allowInsecureCI, os.Getenv("GITHUB_ACTIONS"), os.Getenv("RUNNER_ENVIRONMENT"),
		os.Getenv("ESTERIUM_HOMOLOGATION_DISPOSABLE_CI"),
	); err != nil {
		return err
	}
	if *databaseURLFile == "" {
		return homologation.ErrUnsafeState
	}
	databaseURL, err := readDatabaseURL(*databaseURLFile)
	if err != nil {
		return err
	}
	defer clear(databaseURL)
	ciAllowed := *allowInsecureCI && os.Getenv("GITHUB_ACTIONS") == "true" &&
		os.Getenv("RUNNER_ENVIRONMENT") == "github-hosted" &&
		os.Getenv("ESTERIUM_HOMOLOGATION_DISPOSABLE_CI") == "1"
	if _, err := homologation.ValidateDatabaseURL(string(databaseURL), ciAllowed); err != nil {
		return err
	}
	parsed, err := url.Parse(string(databaseURL))
	if err != nil {
		return homologation.ErrUnsafeState
	}
	if !ciAllowed {
		rootCA := parsed.Query().Get("sslrootcert")
		if rootCA == "" || !filepath.IsAbs(rootCA) {
			return homologation.ErrUnsafeState
		}
		info, err := os.Lstat(rootCA)
		if err != nil || !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 {
			return homologation.ErrUnsafeState
		}
	}
	poolConfig, err := homologation.ParsePoolConfig(string(databaseURL), ciAllowed)
	if err != nil {
		return homologation.ErrUnsafeState
	}
	poolConfig.MaxConns = 4
	pool, err := pgxpool.NewWithConfig(context.Background(), poolConfig)
	if err != nil {
		return homologation.ErrUnsafeState
	}
	defer pool.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
	defer cancel()
	if err := pool.Ping(ctx); err != nil {
		return homologation.ErrUnsafeState
	}
	switch action {
	case homologation.ActionPlan:
		state, err := homologation.Inspect(ctx, pool)
		if err != nil {
			return err
		}
		printSnapshot("PLAN", state, true)
		return nil
	case homologation.ActionProvision:
		before, err := homologation.Inspect(ctx, pool)
		if err != nil {
			return err
		}
		if before.Membership != homologation.StateNotProvisioned {
			printSnapshot("PASS", before, false)
			fmt.Println("No synthetic password was changed.")
			return nil
		}
		if !*passwordStdin {
			return homologation.ErrInvalidCredential
		}
		shared, first, err := readPasswordPair(os.Stdin)
		if err != nil {
			return err
		}
		defer clear(shared)
		defer clear(first)
		state, existed, err := homologation.Provision(ctx, pool, shared, first)
		if err != nil {
			return err
		}
		if existed {
			printSnapshot("PASS", state, false)
			fmt.Println("No synthetic password was changed.")
			return nil
		}
		printSnapshot("PASS", state, false)
		return nil
	case homologation.ActionSuspend, homologation.ActionActivate, homologation.ActionRevoke:
		state, err := homologation.ChangeMembership(ctx, pool, action)
		if err != nil {
			return err
		}
		printSnapshot("PASS", state, false)
		return nil
	default:
		return homologation.ErrUnsafeState
	}
}

func readDatabaseURL(path string) ([]byte, error) {
	absolute, err := filepath.Abs(path)
	if err != nil || strings.HasPrefix(absolute, "\\\\") {
		return nil, homologation.ErrUnsafeState
	}
	info, err := os.Lstat(absolute)
	if err != nil || !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 || info.Size() < 1 || info.Size() > 1<<20 {
		return nil, homologation.ErrUnsafeState
	}
	raw, err := os.ReadFile(absolute)
	if err != nil || len(raw) == 0 || len(raw) > 1<<20 {
		clear(raw)
		return nil, homologation.ErrUnsafeState
	}
	trimmed := append([]byte(nil), bytes.TrimSpace(raw)...)
	clear(raw)
	return trimmed, nil
}

func readPasswordPair(input io.Reader) ([]byte, []byte, error) {
	info, err := os.Stdin.Stat()
	if err != nil || info.Mode()&os.ModeCharDevice != 0 {
		return nil, nil, homologation.ErrInvalidCredential
	}
	raw, err := io.ReadAll(io.LimitReader(input, 2049))
	if err != nil || len(raw) == 0 || len(raw) > 2048 {
		clear(raw)
		return nil, nil, homologation.ErrInvalidCredential
	}
	lines := bytes.Split(raw, []byte{'\n'})
	if len(lines) == 3 && len(lines[2]) == 0 {
		lines = lines[:2]
	}
	if len(lines) != 2 || bytes.Contains(lines[0], []byte{'\r'}) ||
		bytes.Contains(lines[1], []byte{'\r'}) || bytes.Contains(lines[0], []byte{0}) ||
		bytes.Contains(lines[1], []byte{0}) {
		clear(raw)
		return nil, nil, homologation.ErrInvalidCredential
	}
	shared := append([]byte(nil), lines[0]...)
	first := append([]byte(nil), lines[1]...)
	clear(raw)
	if err := homologation.ValidatePasswords(shared, first); err != nil {
		clear(shared)
		clear(first)
		return nil, nil, err
	}
	return shared, first, nil
}

func printSnapshot(prefix string, state homologation.Snapshot, readOnly bool) {
	suffix := ""
	if readOnly {
		suffix = "; no records changed"
	}
	if state.Membership == homologation.StateNotProvisioned {
		fmt.Println(prefix + ": two-company synthetic fixture is ready for homologation" + suffix + ".")
		return
	}
	fmt.Printf("%s: synthetic fixture membership B is %s%s.\n", prefix, state.Membership, suffix)
}

func failureLabel(err error) string {
	switch {
	case errors.Is(err, homologation.ErrCommitUnconfirmed):
		return "FAIL: outcome not confirmed; preserve database and inspect before retry."
	case errors.Is(err, homologation.ErrOpenCash):
		return "FAIL: close the synthetic cash session before changing membership."
	case errors.Is(err, homologation.ErrMembershipRevoked):
		return "FAIL: revoked synthetic membership is terminal; no record was changed."
	case errors.Is(err, homologation.ErrInvalidCredential):
		return "FAIL: synthetic credentials were not accepted; no credentials or values were logged."
	case errors.Is(err, homologation.ErrFixtureConflict):
		return "FAIL: fixture state is inconsistent; preserve database and request review."
	default:
		return "FAIL: homologation fixture operation refused; no secret or database detail was emitted."
	}
}

func clear(value []byte) {
	for i := range value {
		value[i] = 0
	}
}
