package infrastructure

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/example/sistemaemgo/internal/modules/auth/application"
	"github.com/redis/go-redis/v9"
)

// RedisSessionStore stores one exact state per family. Single-key Lua
// transitions avoid a consume/save gap and do not require multi-key atomicity.
type RedisSessionStore struct {
	client *redis.Client
}

var _ application.SessionStore = (*RedisSessionStore)(nil)

func NewRedisSessionStore(client *redis.Client) *RedisSessionStore {
	return &RedisSessionStore{client: client}
}

func sessionKey(id string) string { return "auth:session:v1:" + id }

func encodeSession(state application.SessionState) (string, error) {
	data, err := json.Marshal(state)
	return string(data), err
}

func (s *RedisSessionStore) ready(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if s == nil || s.client == nil {
		return errors.New("session backend unavailable")
	}
	return nil
}

func (s *RedisSessionStore) Create(ctx context.Context, state application.SessionState, ttl time.Duration) (bool, error) {
	if err := s.ready(ctx); err != nil {
		return false, err
	}
	if !state.Valid() || state.Generation != 1 || !application.ValidSessionTTL(ttl) {
		return false, application.ErrInvalidSessionState
	}
	value, err := encodeSession(state)
	if err != nil {
		return false, err
	}
	return s.client.SetNX(ctx, sessionKey(state.FamilyID), value, ttl).Result()
}

func (s *RedisSessionStore) Active(ctx context.Context, scope application.SessionScope) (bool, error) {
	if err := s.ready(ctx); err != nil {
		return false, err
	}
	if !scope.Valid() {
		return false, application.ErrInvalidSessionState
	}
	raw, err := s.client.Get(ctx, sessionKey(scope.FamilyID)).Result()
	if errors.Is(err, redis.Nil) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var state application.SessionState
	if err := json.Unmarshal([]byte(raw), &state); err != nil || !state.Valid() || state.FamilyID != scope.FamilyID {
		return false, application.ErrInvalidSessionState
	}
	// Require the same canonical representation used by CAS, even if storage
	// contains unexpected extra fields or duplicate JSON properties.
	canonical, err := encodeSession(state)
	if err != nil || raw != canonical {
		return false, application.ErrInvalidSessionState
	}
	return state.SessionScope == scope, nil
}

func (s *RedisSessionStore) Transition(ctx context.Context, old, next application.SessionState, ttl time.Duration) (bool, error) {
	if err := s.ready(ctx); err != nil {
		return false, err
	}
	if !application.ValidSessionTransition(old, next) || !application.ValidSessionTTL(ttl) {
		return false, application.ErrInvalidSessionState
	}
	before, err := encodeSession(old)
	if err != nil {
		return false, err
	}
	after, err := encodeSession(next)
	if err != nil {
		return false, err
	}
	const script = `
local v = redis.call('GET', KEYS[1])
if not v or v ~= ARGV[1] then return 0 end
redis.call('SET', KEYS[1], ARGV[2], 'EX', ARGV[3])
return 1
`
	n, err := s.client.Eval(ctx, script, []string{sessionKey(old.FamilyID)}, before, after, int64(ttl/time.Second)).Int()
	return n == 1 && err == nil, err
}

func (s *RedisSessionStore) Revoke(ctx context.Context, state application.SessionState) (bool, error) {
	if err := s.ready(ctx); err != nil {
		return false, err
	}
	if !state.Valid() {
		return false, application.ErrInvalidSessionState
	}
	value, err := encodeSession(state)
	if err != nil {
		return false, err
	}
	const script = `
local v = redis.call('GET', KEYS[1])
if not v or v ~= ARGV[1] then return 0 end
redis.call('DEL', KEYS[1])
return 1
`
	n, err := s.client.Eval(ctx, script, []string{sessionKey(state.FamilyID)}, value).Int()
	return n == 1 && err == nil, err
}
