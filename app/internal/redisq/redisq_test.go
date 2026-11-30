package redisq

import (
	"bufio"
	"context"
	"net"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeRedis is a tiny in-process RESP server that understands the handful of
// list commands the queue uses. It lets us test the client without Redis.
func fakeRedis(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	lists := map[string][]string{}
	var mu sync.Mutex
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				rd := bufio.NewReader(c)
				for {
					v, err := readReply(rd)
					if err != nil {
						return
					}
					arr := v.([]any)
					args := make([]string, len(arr))
					for i, a := range arr {
						args[i] = a.(string)
					}
					var out string
					mu.Lock()
					switch strings.ToUpper(args[0]) {
					case "PING":
						out = "+PONG\r\n"
					case "LPUSH":
						lists[args[1]] = append([]string{args[2]}, lists[args[1]]...)
						out = ":1\r\n"
					case "LLEN":
						out = ":" + strconv.Itoa(len(lists[args[1]])) + "\r\n"
					case "BLMOVE", "LMOVE":
						l := lists[args[1]]
						if len(l) == 0 {
							out = "$-1\r\n"
							break
						}
						v := l[len(l)-1]
						lists[args[1]] = l[:len(l)-1]
						if strings.ToUpper(args[4]) == "LEFT" {
							lists[args[2]] = append([]string{v}, lists[args[2]]...)
						} else {
							lists[args[2]] = append(lists[args[2]], v)
						}
						out = "$" + strconv.Itoa(len(v)) + "\r\n" + v + "\r\n"
					case "LREM":
						l := lists[args[1]]
						for i, x := range l {
							if x == args[3] {
								lists[args[1]] = append(l[:i], l[i+1:]...)
								break
							}
						}
						out = ":1\r\n"
					default:
						out = "-ERR unknown command\r\n"
					}
					mu.Unlock()
					c.Write([]byte(out))
				}
			}(c)
		}
	}()
	return ln.Addr().String()
}

func TestReliableQueueRoundTrip(t *testing.T) {
	ctx := context.Background()
	c := New(fakeRedis(t), "", false, 2)
	defer c.Close()
	q := Queue{Name: "jobs"}

	if err := c.Ping(ctx); err != nil {
		t.Fatalf("ping: %v", err)
	}
	for _, id := range []string{"1", "2"} {
		if err := c.LPush(ctx, q.Pending(), id); err != nil {
			t.Fatal(err)
		}
	}
	// FIFO: first pushed is first moved.
	id, ok, err := c.BLMove(ctx, q.Pending(), q.Processing("w1"), time.Second)
	if err != nil || !ok || id != "1" {
		t.Fatalf("BLMove got %q %v %v", id, ok, err)
	}
	if n, _ := c.LLen(ctx, q.Processing("w1")); n != 1 {
		t.Fatalf("processing len = %d, want 1", n)
	}
	if err := c.LRem(ctx, q.Processing("w1"), id); err != nil {
		t.Fatal(err)
	}
	if n, _ := c.LLen(ctx, q.Processing("w1")); n != 0 {
		t.Fatalf("processing len after ack = %d", n)
	}
	// Reaper path: move an orphaned job back to pending.
	_, _, _ = c.BLMove(ctx, q.Pending(), q.Processing("dead"), time.Second)
	moved, err := c.LMoveTail(ctx, q.Processing("dead"), q.Pending())
	if err != nil || !moved {
		t.Fatalf("reaper move failed: %v %v", moved, err)
	}
	if n, _ := c.LLen(ctx, q.Pending()); n != 1 {
		t.Fatalf("pending len after reap = %d, want 1", n)
	}
	// Empty list returns ok=false, not an error.
	_, _, _ = c.BLMove(ctx, q.Pending(), q.Processing("w1"), time.Second)
	_, ok, err = c.BLMove(ctx, q.Pending(), q.Processing("w1"), time.Second)
	if err != nil || ok {
		t.Fatalf("expected empty: ok=%v err=%v", ok, err)
	}
}

func TestErrorReply(t *testing.T) {
	c := New(fakeRedis(t), "", false, 1)
	_, err := c.Do(context.Background(), 0, "NOPE")
	if _, ok := err.(RedisError); !ok {
		t.Fatalf("want RedisError, got %v", err)
	}
	// Connection must still be usable after an error reply.
	if err := c.Ping(context.Background()); err != nil {
		t.Fatal(err)
	}
}
