// Package redisq is a deliberately small Redis (RESP2) client plus a
// "reliable queue" on top of it. It uses only the Go standard library so the
// stand-in app has a single third-party dependency (the Postgres driver).
//
// Reliable queue pattern (no job is ever only in a worker's memory):
//
//	API     LPUSH  <q>:pending  <id>
//	worker  BLMOVE <q>:pending  <q>:processing:<worker>  RIGHT LEFT   (atomic hand-off)
//	worker  ...process...
//	worker  LREM   <q>:processing:<worker> 1 <id>                     (ack)
//
// If a worker dies (OOM, SIGKILL, node loss) its processing list survives in
// Redis. A reaper notices the worker's heartbeat key has expired and moves the
// items back to <q>:pending, so the job is retried (at-least-once delivery).
package redisq

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"
)

// ErrNil is returned when Redis answers with a nil bulk string / nil array.
var ErrNil = errors.New("redis: nil")

// Client is a goroutine-safe client backed by a fixed-size connection pool.
type Client struct {
	addr     string
	password string
	useTLS   bool
	pool     chan *conn
	dialTO   time.Duration
}

type conn struct {
	nc net.Conn
	rd *bufio.Reader
}

// New creates a client. poolSize must be >= the number of goroutines that may
// block in BLMOVE at the same time, otherwise callers wait for a connection.
func New(addr, password string, useTLS bool, poolSize int) *Client {
	if poolSize < 1 {
		poolSize = 1
	}
	c := &Client{addr: addr, password: password, useTLS: useTLS, pool: make(chan *conn, poolSize), dialTO: 3 * time.Second}
	for i := 0; i < poolSize; i++ {
		c.pool <- nil // lazily dialled
	}
	return c
}

func (c *Client) dial(ctx context.Context) (*conn, error) {
	d := net.Dialer{Timeout: c.dialTO}
	var nc net.Conn
	var err error
	if c.useTLS {
		nc, err = (&tls.Dialer{NetDialer: &d, Config: &tls.Config{MinVersion: tls.VersionTLS12}}).DialContext(ctx, "tcp", c.addr)
	} else {
		nc, err = d.DialContext(ctx, "tcp", c.addr)
	}
	if err != nil {
		return nil, err
	}
	cn := &conn{nc: nc, rd: bufio.NewReader(nc)}
	if c.password != "" {
		if _, err := cn.do(time.Now().Add(c.dialTO), "AUTH", c.password); err != nil {
			nc.Close()
			return nil, fmt.Errorf("redis auth: %w", err)
		}
	}
	return cn, nil
}

// Do sends one command. blockFor extends the socket deadline for blocking
// commands (BLMOVE) so the read does not time out before Redis answers.
func (c *Client) Do(ctx context.Context, blockFor time.Duration, args ...string) (any, error) {
	var cn *conn
	select {
	case cn = <-c.pool:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	var err error
	if cn == nil {
		if cn, err = c.dial(ctx); err != nil {
			c.pool <- nil
			return nil, err
		}
	}
	deadline := time.Now().Add(5*time.Second + blockFor)
	v, err := cn.do(deadline, args...)
	var rerr RedisError
	if err != nil && !errors.As(err, &rerr) && !errors.Is(err, ErrNil) {
		// Network/protocol error: drop the connection, redial next time.
		cn.nc.Close()
		cn = nil
	}
	c.pool <- cn
	return v, err
}

// Close closes idle pooled connections.
func (c *Client) Close() {
	for i := 0; i < cap(c.pool); i++ {
		if cn := <-c.pool; cn != nil {
			cn.nc.Close()
		}
	}
}

// RedisError is an error reply ("-ERR ...") from the server.
type RedisError string

func (e RedisError) Error() string { return "redis: " + string(e) }

func (cn *conn) do(deadline time.Time, args ...string) (any, error) {
	_ = cn.nc.SetDeadline(deadline)
	var b strings.Builder
	fmt.Fprintf(&b, "*%d\r\n", len(args))
	for _, a := range args {
		fmt.Fprintf(&b, "$%d\r\n%s\r\n", len(a), a)
	}
	if _, err := cn.nc.Write([]byte(b.String())); err != nil {
		return nil, err
	}
	return readReply(cn.rd)
}

func readLine(rd *bufio.Reader) (string, error) {
	line, err := rd.ReadString('\n')
	if err != nil {
		return "", err
	}
	if len(line) < 2 || line[len(line)-2] != '\r' {
		return "", fmt.Errorf("redis: malformed line %q", line)
	}
	return line[:len(line)-2], nil
}

// readReply parses one RESP2 value: +simple, -error, :int, $bulk, *array.
func readReply(rd *bufio.Reader) (any, error) {
	line, err := readLine(rd)
	if err != nil {
		return nil, err
	}
	if line == "" {
		return nil, errors.New("redis: empty reply")
	}
	switch line[0] {
	case '+':
		return line[1:], nil
	case '-':
		return nil, RedisError(line[1:])
	case ':':
		return strconv.ParseInt(line[1:], 10, 64)
	case '$':
		n, err := strconv.Atoi(line[1:])
		if err != nil {
			return nil, err
		}
		if n < 0 {
			return nil, ErrNil
		}
		buf := make([]byte, n+2)
		if _, err := ioReadFull(rd, buf); err != nil {
			return nil, err
		}
		return string(buf[:n]), nil
	case '*':
		n, err := strconv.Atoi(line[1:])
		if err != nil {
			return nil, err
		}
		if n < 0 {
			return nil, ErrNil
		}
		out := make([]any, n)
		for i := range out {
			v, err := readReply(rd)
			if err != nil && !errors.Is(err, ErrNil) {
				return nil, err
			}
			out[i] = v
		}
		return out, nil
	}
	return nil, fmt.Errorf("redis: unknown reply type %q", line[0])
}

func ioReadFull(rd *bufio.Reader, buf []byte) (int, error) {
	n := 0
	for n < len(buf) {
		m, err := rd.Read(buf[n:])
		n += m
		if err != nil {
			return n, err
		}
	}
	return n, nil
}

// ---- typed helpers -------------------------------------------------------

func (c *Client) Ping(ctx context.Context) error {
	_, err := c.Do(ctx, 0, "PING")
	return err
}

func (c *Client) LPush(ctx context.Context, key, val string) error {
	_, err := c.Do(ctx, 0, "LPUSH", key, val)
	return err
}

func (c *Client) LLen(ctx context.Context, key string) (int64, error) {
	v, err := c.Do(ctx, 0, "LLEN", key)
	if err != nil {
		return 0, err
	}
	return v.(int64), nil
}

// BLMove atomically moves the tail of src to the head of dst, blocking up to
// timeout. ok=false means the timeout expired with nothing to move.
func (c *Client) BLMove(ctx context.Context, src, dst string, timeout time.Duration) (string, bool, error) {
	v, err := c.Do(ctx, timeout, "BLMOVE", src, dst, "RIGHT", "LEFT", strconv.FormatFloat(timeout.Seconds(), 'f', 1, 64))
	if errors.Is(err, ErrNil) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return v.(string), true, nil
}

// LMoveTail moves one element from the tail of src to the tail of dst
// (used by the reaper so recovered jobs are picked up next).
func (c *Client) LMoveTail(ctx context.Context, src, dst string) (bool, error) {
	_, err := c.Do(ctx, 0, "LMOVE", src, dst, "RIGHT", "RIGHT")
	if errors.Is(err, ErrNil) {
		return false, nil
	}
	return err == nil, err
}

func (c *Client) LRem(ctx context.Context, key, val string) error {
	_, err := c.Do(ctx, 0, "LREM", key, "1", val)
	return err
}

func (c *Client) SetEX(ctx context.Context, key, val string, ttl time.Duration) error {
	_, err := c.Do(ctx, 0, "SET", key, val, "EX", strconv.Itoa(int(ttl.Seconds())))
	return err
}

// SetNX returns true if the key was set (i.e. the lock was acquired).
func (c *Client) SetNX(ctx context.Context, key, val string, ttl time.Duration) (bool, error) {
	_, err := c.Do(ctx, 0, "SET", key, val, "NX", "EX", strconv.Itoa(int(ttl.Seconds())))
	if errors.Is(err, ErrNil) {
		return false, nil
	}
	return err == nil, err
}

func (c *Client) Exists(ctx context.Context, key string) (bool, error) {
	v, err := c.Do(ctx, 0, "EXISTS", key)
	if err != nil {
		return false, err
	}
	return v.(int64) == 1, nil
}

func (c *Client) Del(ctx context.Context, key string) error {
	_, err := c.Do(ctx, 0, "DEL", key)
	return err
}

// Scan returns all keys matching pattern (SCAN is non-blocking for Redis).
func (c *Client) Scan(ctx context.Context, pattern string) ([]string, error) {
	var keys []string
	cursor := "0"
	for {
		v, err := c.Do(ctx, 0, "SCAN", cursor, "MATCH", pattern, "COUNT", "200")
		if err != nil {
			return nil, err
		}
		arr, ok := v.([]any)
		if !ok || len(arr) != 2 {
			return nil, errors.New("redis: bad SCAN reply")
		}
		cursor, _ = arr[0].(string)
		batch, _ := arr[1].([]any)
		for _, k := range batch {
			if s, ok := k.(string); ok {
				keys = append(keys, s)
			}
		}
		if cursor == "0" {
			return keys, nil
		}
	}
}

// ---- queue naming ---------------------------------------------------------

type Queue struct{ Name string }

func (q Queue) Pending() string                 { return q.Name + ":pending" }
func (q Queue) Processing(worker string) string { return q.Name + ":processing:" + worker }
func (q Queue) ProcessingPattern() string       { return q.Name + ":processing:*" }
func (q Queue) Heartbeat(worker string) string  { return q.Name + ":heartbeat:" + worker }
func (q Queue) ReaperLock() string              { return q.Name + ":reaper-lock" }
func (q Queue) WorkerFromProcessing(key string) string {
	return strings.TrimPrefix(key, q.Name+":processing:")
}
