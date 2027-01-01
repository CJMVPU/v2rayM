package dns

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	fdns "github.com/xtls/xray-core/app/dns/types"
	"golang.org/x/net/dns/dnsmessage"
)

// The first HTTP/2 connection accepts streams and PINGs but never replies to
// DNS POSTs. Only a new connection can succeed; the resolver instance stays live.
func TestV2rayMDoHRecoversOnFreshConnection(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var first string
	server := &http.Server{Protocols: new(http.Protocols), Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Error("expected HTTP/2")
		}
		mu.Lock()
		if first == "" {
			first = r.RemoteAddr
		}
		stalled := first == r.RemoteAddr
		mu.Unlock()
		if stalled {
			<-r.Context().Done()
			return
		}
		io.Copy(w, r.Body)
	})}
	server.Protocols.SetUnencryptedHTTP2(true)
	go server.Serve(listener)
	defer server.Close()
	endpoint, err := url.Parse("https://" + listener.Addr().String() + "/dns-query")
	if err != nil {
		t.Fatal(err)
	}
	resolver := NewDoHNameServer(endpoint, nil, true, false, false, 0, nil)
	original := resolver.pool.client
	query := func(timeout time.Duration) ([]byte, error) {
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		return resolver.dohHTTPSContext(ctx, []byte("fixture"))
	}
	for i := 0; i < 2; i++ {
		if _, err := query(250 * time.Millisecond); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("attempt %d: %v", i, err)
		}
		if i == 0 && resolver.pool.client != original {
			t.Fatal("one timeout retired the resolver pool")
		}
	}
	result, err := query(2 * time.Second)
	if err != nil || string(result) != "fixture" {
		t.Fatalf("new connection: %q %v", result, err)
	}
	resolver.pool.client.CloseIdleConnections()
}

func TestV2rayMDoHIgnoresOverlappingAndObsoleteFailures(t *testing.T) {
	endpoint, _ := url.Parse("https://127.0.0.1/dns-query")
	r := NewDoHNameServer(endpoint, nil, true, false, false, 0, nil)
	r.autoRenewCooldown = 0 // Isolate overlapping/obsolete failure rules from cooldown.
	first := r.pool.client
	batch := time.Now()
	r.recordExchange(first, batch, context.DeadlineExceeded)
	r.recordExchange(first, batch, context.DeadlineExceeded)
	if first != r.pool.client {
		t.Fatal("concurrent failures retired pool")
	}
	r.recordExchange(first, time.Now(), nil)
	r.recordExchange(first, time.Now(), context.Canceled)
	r.recordExchange(first, time.Now(), context.DeadlineExceeded)
	if first != r.pool.client {
		t.Fatal("success or cancellation counted as failure")
	}
	// Consecutive time.Now calls can share a tick. Model a request
	// started strictly after the first timeout, as for the next pool.
	if r.firstTimeout.IsZero() {
		t.Fatal("first timeout was not recorded")
	}
	r.recordExchange(first, r.firstTimeout.Add(time.Nanosecond), context.DeadlineExceeded)
	second := r.pool.client
	if first == second {
		t.Fatal("separate timeouts did not renew pool")
	}
	r.recordExchange(second, time.Now(), context.DeadlineExceeded)
	r.recordExchange(first, time.Now(), nil)
	r.recordExchange(second, r.firstTimeout.Add(time.Nanosecond), context.DeadlineExceeded)
	if second == r.pool.client {
		t.Fatal("obsolete success changed current pool state")
	}
}

func TestV2rayMDoHWakeDrain(t *testing.T) {
	endpoint, _ := url.Parse("https://127.0.0.1/dns-query")
	r := NewDoHNameServer(endpoint, nil, true, false, false, 0, nil)
	d := &DNS{clients: []*Client{{server: r}}}
	original := r.pool.client
	r.recordExchange(original, time.Now(), context.DeadlineExceeded)
	ok, failed, _ := d.SampleDoH(true)
	if ok != 0 || failed != 1 || original == r.pool.client || !r.firstTimeout.IsZero() {
		t.Fatal("resolver generation not renewed")
	}
	r.recordExchange(original, time.Now(), context.DeadlineExceeded)
	_, failed, _ = d.SampleDoH(false)
	if failed != 0 {
		t.Fatal("obsolete result counted")
	}
}

func stallPeer(t *testing.T, stuck *atomic.Bool, first chan struct{}) *Client {
	return countedPeer(t, stuck, first, new(atomic.Int64))
}

func countedPeer(t *testing.T, stuck *atomic.Bool, first chan struct{}, calls *atomic.Int64) *Client {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Protocols: new(http.Protocols), Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		data, err := io.ReadAll(r.Body)
		if err != nil {
			return
		}
		calls.Add(1)
		if stuck.Load() {
			select {
			case first <- struct{}{}:
			default:
			}
			<-r.Context().Done()
			return
		}
		var msg dnsmessage.Message
		if err := msg.Unpack(data); err != nil {
			t.Error(err)
			return
		}
		msg.Response = true
		msg.Additionals = nil
		msg.Answers = []dnsmessage.Resource{{Header: dnsmessage.ResourceHeader{Name: msg.Questions[0].Name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET, TTL: 60}, Body: &dnsmessage.AResource{A: [4]byte{192, 0, 2, 1}}}}
		reply, err := msg.Pack()
		if err != nil {
			t.Error(err)
			return
		}
		w.Header().Set("Content-Type", "application/dns-message")
		w.Write(reply)
	})}
	server.Protocols.SetUnencryptedHTTP2(true)
	go server.Serve(l)
	t.Cleanup(func() { server.Close() })
	endpoint, _ := url.Parse("https://" + l.Addr().String() + "/dns-query")
	ns := NewDoHNameServer(endpoint, nil, true, false, false, 0, nil)
	return &Client{server: ns, ipOption: &fdns.IPOption{IPv4Enable: true}, timeoutMs: 4 * time.Second, policyID: 1}
}

func TestV2rayMDoHParallelStall(t *testing.T) {
	opt := fdns.IPOption{IPv4Enable: true}
	for _, mode := range []string{"one-slow", "both-slow", "wake-same-name", "wake-other-name", "recovered-after-first-timeout"} {
		t.Run(mode, func(t *testing.T) {
			t.Parallel()
			var a, b atomic.Bool
			a.Store(true)
			b.Store(mode != "one-slow")
			first := make(chan struct{}, 2)
			d := &DNS{ctx: context.Background(), clients: []*Client{stallPeer(t, &a, first), stallPeer(t, &b, first)}, enableParallelQuery: true}
			lookup := func(name string, tag string) bool {
				start := time.Now()
				ips, _, e := d.parallelQuery(context.Background(), name, opt)
				t.Logf("probe %s %s %v ips=%d err=%v", mode, tag, time.Since(start), len(ips), e)
				return len(ips) > 0
			}
			if mode == "one-slow" || mode == "both-slow" {
				start := time.Now()
				if lookup("test.invalid", "original") != (mode == "one-slow") {
					t.Error("unexpected result")
				}
				if mode == "one-slow" && time.Since(start) > time.Second {
					t.Error("waited for loser")
				}
				for {
					single, dual, _, _ := d.SampleDoHDiagnostics()
					if single+dual > 0 {
						if (mode == "one-slow" && single != 1) || (mode == "both-slow" && dual != 1) {
							t.Fatal(single, dual)
						}
						break
					}
					if time.Since(start) > 6*time.Second {
						t.Fatal("timeout counts missing")
					}
					time.Sleep(10 * time.Millisecond)
				}
				return
			}
			done := make(chan bool, 1)
			go func() { done <- lookup("test.invalid", "original") }()
			for range 2 {
				select {
				case <-first:
				case <-time.After(2 * time.Second):
					t.Fatal("no initial query")
				}
			}
			if mode == "recovered-after-first-timeout" {
				<-done
				a.Store(false)
				b.Store(false)
				if !lookup("test.invalid", "retry") {
					t.Error("retry failed")
				}
				return
			}
			time.Sleep(100 * time.Millisecond)
			d.SampleDoH(true)
			a.Store(false)
			b.Store(false)
			name := "test.invalid"
			if mode == "wake-other-name" {
				name = "other.invalid"
			}
			start := time.Now()
			ok := lookup(name, "after-pool-change")
			if <-done || !ok || time.Since(start) > time.Second {
				t.Error("unexpected pool change outcome")
			}
			if !lookup("test.invalid", "next-retry") {
				t.Error("retry failed")
			}
		})
	}
}

func TestV2rayMDoHRejectsLatePublication(t *testing.T) {
	for _, off := range []bool{true, false} {
		endpoint, _ := url.Parse("https://127.0.0.1/dns-query")
		s := NewDoHNameServer(endpoint, nil, true, off, false, 0, nil)
		d := &DNS{clients: []*Client{{server: s}}}
		old := s.currentPool()
		d.SampleDoH(true)
		req := &dnsRequest{domain: "late.invalid.", reqType: dnsmessage.TypeA, start: time.Now()}
		fresh := &IPRecord{IP: []net.IP{net.IPv4(192, 0, 2, 1)}, Expire: time.Now().Add(time.Minute)}
		if !s.publishCurrent(context.Background(), s.currentPool(), req, fresh) {
			t.Fatal("fresh reply lost")
		}
		sub, _ := s.cacheController.registerSubscribers(req.domain, fdns.IPOption{IPv4Enable: true})
		if s.publishCurrent(context.Background(), old, req, &IPRecord{Expire: time.Now().Add(time.Hour)}) {
			t.Fatal("retired answer accepted")
		}
		select {
		case <-sub.Wait():
			t.Fatal("stale publication")
		default:
		}
		sub.Close()
		if !off && s.cacheController.findRecords(req.domain).A != fresh {
			t.Fatal("cache overwritten")
		}
		_, _, _, renewed := d.SampleDoHDiagnostics()
		if renewed != 1 {
			t.Fatal(renewed)
		}
	}
}

func TestV2rayMDoHJoinedDeadline(t *testing.T) {
	var stuck atomic.Bool
	stuck.Store(true)
	var calls atomic.Int64
	first := make(chan struct{}, 1)
	client := countedPeer(t, &stuck, first, &calls)
	d := &DNS{clients: []*Client{client}}
	query := func(ctx context.Context) error {
		ips, _, err := client.QueryIP(ctx, "joined.invalid", fdns.IPOption{IPv4Enable: true})
		if err == nil && len(ips) != 1 {
			return errors.New("missing IP")
		}
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	leader := make(chan error, 1)
	go func() { leader <- query(ctx) }()
	select {
	case <-first:
	case <-ctx.Done():
		t.Fatal("query missing")
	}
	const followers = 24
	done := make(chan error, followers)
	for range followers {
		go func() { done <- query(context.Background()) }()
	}
	short, stop := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer stop()
	start := time.Now()
	if !errors.Is(query(short), context.DeadlineExceeded) || time.Since(start) > 700*time.Millisecond {
		t.Fatal("follower ignored deadline")
	}
	stuck.Store(false)
	if !errors.Is(<-leader, context.DeadlineExceeded) {
		t.Fatal("initial deadline lost")
	}
	for range followers {
		if err := <-done; err != nil {
			t.Fatal("late waiter failed", err)
		}
	}
	_, _, joined, _ := d.SampleDoHDiagnostics()
	if joined < followers || calls.Load() != 2 {
		t.Fatalf("joins %d exchanges %d", joined, calls.Load())
	}
}

func TestV2rayMDoHRepeatedTimeoutClassification(t *testing.T) {
	var stuck atomic.Bool
	stuck.Store(true)
	a, b := stallPeer(t, &stuck, nil), stallPeer(t, &stuck, nil)
	a.timeoutMs, b.timeoutMs = 100*time.Millisecond, 100*time.Millisecond
	d := &DNS{ctx: context.Background(), clients: []*Client{a, b}}
	for i := range 8 {
		d.parallelQuery(context.Background(), "timeout.invalid", fdns.IPOption{IPv4Enable: true})
		single, dual, _, _ := d.SampleDoHDiagnostics()
		if single != 0 || dual != 1 {
			t.Fatalf("round %d: single %d dual %d", i, single, dual)
		}
		// QueryIP may return before its transport records the failure.
		deadline := time.Now().Add(time.Second)
		var failed int64
		for failed < 2 {
			_, n, _ := d.SampleDoH(false)
			failed += n
			if time.Now().After(deadline) {
				t.Fatal("missing transport failure")
			}
			time.Sleep(time.Millisecond)
		}
	}
}

func TestV2rayMDoHNoRetryOnRetirement(t *testing.T) {
	var stuck atomic.Bool
	stuck.Store(true)
	var calls atomic.Int64
	c := countedPeer(t, &stuck, nil, &calls)
	d := &DNS{clients: []*Client{c}}
	done := make(chan error, 2)
	for range 2 {
		go func() {
			_, _, e := c.QueryIP(context.Background(), "retire.invalid", fdns.IPOption{IPv4Enable: true})
			done <- e
		}()
	}
	deadline := time.Now().Add(time.Second)
	for {
		_, _, joined, _ := d.SampleDoHDiagnostics()
		if joined == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("not joined")
		}
		time.Sleep(time.Millisecond)
	}
	d.SampleDoH(true)
	for range 2 {
		if !errors.Is(<-done, context.Canceled) {
			t.Fatal("retired flight retried")
		}
	}
	if calls.Load() > 1 {
		t.Fatal("duplicate query")
	}
}

func TestV2rayMDoHTimeoutPreservesSiblingAnswer(t *testing.T) {
	for _, code := range []dnsmessage.RCode{dnsmessage.RCodeNameError, dnsmessage.RCodeSuccess} {
		var stalled atomic.Bool
		stalled.Store(true)
		slow := stallPeer(t, &stalled, nil)
		slow.timeoutMs = 200 * time.Millisecond
		other := stallPeer(t, &stalled, nil)
		s := other.server.(*DoHNameServer)
		req := &dnsRequest{domain: "negative.invalid.", reqType: dnsmessage.TypeA, start: time.Now()}
		s.publishCurrent(context.Background(), s.currentPool(), req, &IPRecord{Expire: time.Now().Add(time.Minute), RCode: code})
		d := &DNS{ctx: context.Background(), clients: []*Client{slow, other}}
		_, _, err := d.parallelQuery(context.Background(), "negative.invalid", fdns.IPOption{IPv4Enable: true})
		if code == dnsmessage.RCodeSuccess {
			if !errors.Is(err, fdns.ErrEmptyResponse) {
				t.Fatalf("lost NODATA: %v", err)
			}
		} else if fdns.RCodeFromError(err) != uint16(code) {
			t.Fatalf("lost NXDOMAIN: %v", err)
		}
		single, dual, _, _ := d.SampleDoHDiagnostics()
		if single != 1 || dual != 0 {
			t.Fatal(single, dual)
		}
	}
}

func TestV2rayMDoHIndependentRacesNeverCountAsDual(t *testing.T) {
	var stuck atomic.Bool
	stuck.Store(true)
	a, b := stallPeer(t, &stuck, nil), stallPeer(t, &stuck, nil)
	a.timeoutMs, b.timeoutMs = 200*time.Millisecond, 200*time.Millisecond
	b.policyID = 2
	d := &DNS{ctx: context.Background(), clients: []*Client{a, b}}
	d.parallelQuery(context.Background(), "separate.invalid", fdns.IPOption{IPv4Enable: true})
	single, dual, _, _ := d.SampleDoHDiagnostics()
	if single != 2 || dual != 0 {
		t.Fatal(single, dual)
	}
}

func TestV2rayMDoHAutoRenewCooldown(t *testing.T) {
	endpoint, _ := url.Parse("https://127.0.0.1/dns-query")
	r := NewDoHNameServer(endpoint, nil, true, false, false, 0, nil)
	if r.autoRenewCooldown != dohAutoRenewCooldown {
		t.Fatalf("default cooldown = %v, want %v", r.autoRenewCooldown, dohAutoRenewCooldown)
	}
	d := &DNS{clients: []*Client{{server: r}}}
	first := r.pool.client

	// First consecutive timeout pair rotates immediately.
	r.recordExchange(first, time.Now(), context.DeadlineExceeded)
	r.recordExchange(first, r.firstTimeout.Add(time.Nanosecond), context.DeadlineExceeded)
	second := r.pool.client
	if second == first {
		t.Fatal("first consecutive timeouts did not renew pool")
	}

	// Second consecutive timeout pair within cooldown is suppressed.
	r.recordExchange(second, time.Now(), context.DeadlineExceeded)
	r.recordExchange(second, r.firstTimeout.Add(time.Nanosecond), context.DeadlineExceeded)
	if r.pool.client != second {
		t.Fatal("cooldown did not suppress rapid auto-renewal")
	}

	// Explicit wake/health renewal bypasses cooldown and clears cooldown timer.
	d.SampleDoH(true)
	third := r.pool.client
	if third == second {
		t.Fatal("explicit SampleDoH(true) was blocked by cooldown")
	}

	// Once cooldown elapses, timeout-driven auto-renewal resumes.
	r.autoRenewCooldown = 30 * time.Millisecond
	r.recordExchange(third, time.Now(), context.DeadlineExceeded)
	r.recordExchange(third, r.firstTimeout.Add(time.Nanosecond), context.DeadlineExceeded)
	fourth := r.pool.client
	if fourth == third {
		t.Fatal("post-wake consecutive timeouts did not renew pool")
	}
	r.recordExchange(fourth, time.Now(), context.DeadlineExceeded)
	r.recordExchange(fourth, r.firstTimeout.Add(time.Nanosecond), context.DeadlineExceeded)
	if r.pool.client != fourth {
		t.Fatal("short cooldown did not suppress immediate retry rotation")
	}
	time.Sleep(40 * time.Millisecond)
	r.recordExchange(fourth, r.firstTimeout.Add(time.Nanosecond), context.DeadlineExceeded)
	if r.pool.client == fourth {
		t.Fatal("pool did not renew after cooldown elapsed")
	}
}

func TestV2rayMDoHShortBudgetRetry(t *testing.T) {
	t.Run("skips-under-min-budget", func(t *testing.T) {
		var stuck atomic.Bool
		stuck.Store(true)
		var calls atomic.Int64
		first := make(chan struct{}, 1)
		c := countedPeer(t, &stuck, first, &calls)
		ns := c.server.(*DoHNameServer)
		if ns.minRetryBudget != dohMinRetryBudget {
			t.Fatalf("default minRetryBudget = %v, want %v", ns.minRetryBudget, dohMinRetryBudget)
		}

		leaderCtx, cancelLeader := context.WithTimeout(context.Background(), 250*time.Millisecond)
		defer cancelLeader()
		leaderErr := make(chan error, 1)
		go func() {
			_, _, err := c.QueryIP(leaderCtx, "short-skip.invalid", fdns.IPOption{IPv4Enable: true})
			leaderErr <- err
		}()
		select {
		case <-first:
		case <-time.After(time.Second):
			t.Fatal("leader query did not start")
		}

		// Follower has ~350ms remaining after leader times out (< 800ms minRetryBudget).
		followerCtx, cancelFollower := context.WithTimeout(context.Background(), 600*time.Millisecond)
		defer cancelFollower()
		followerErr := make(chan error, 1)
		go func() {
			_, _, err := c.QueryIP(followerCtx, "short-skip.invalid", fdns.IPOption{IPv4Enable: true})
			followerErr <- err
		}()

		if !errors.Is(<-leaderErr, context.DeadlineExceeded) {
			t.Fatal("leader did not time out")
		}
		if !errors.Is(<-followerErr, context.DeadlineExceeded) {
			t.Fatal("follower did not return timeout")
		}
		if got := calls.Load(); got != 1 {
			t.Fatalf("expected 1 exchange (skipped sub-budget retry), got %d", got)
		}
	})

	t.Run("retry-timeout-does-not-rotate", func(t *testing.T) {
		var stuck atomic.Bool
		stuck.Store(true)
		var calls atomic.Int64
		first := make(chan struct{}, 2)
		c := countedPeer(t, &stuck, first, &calls)
		ns := c.server.(*DoHNameServer)
		d := &DNS{clients: []*Client{c}}
		initial := ns.currentPool()

		leaderCtx, cancelLeader := context.WithTimeout(context.Background(), 200*time.Millisecond)
		defer cancelLeader()
		leaderErr := make(chan error, 1)
		go func() {
			_, _, err := c.QueryIP(leaderCtx, "retry-no-rot.invalid", fdns.IPOption{IPv4Enable: true})
			leaderErr <- err
		}()
		select {
		case <-first:
		case <-time.After(time.Second):
			t.Fatal("leader query did not start")
		}

		// Follower has ~1000ms remaining after leader times out (>= 800ms minRetryBudget).
		followerCtx, cancelFollower := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		defer cancelFollower()
		followerErr := make(chan error, 1)
		go func() {
			_, _, err := c.QueryIP(followerCtx, "retry-no-rot.invalid", fdns.IPOption{IPv4Enable: true})
			followerErr <- err
		}()

		if !errors.Is(<-leaderErr, context.DeadlineExceeded) {
			t.Fatal("leader did not time out")
		}
		if !errors.Is(<-followerErr, context.DeadlineExceeded) {
			t.Fatal("follower retry did not time out")
		}
		// QueryIP can return on ctx.Done() slightly before recordExchangeContext runs.
		waitDeadline := time.Now().Add(time.Second)
		var failed int64
		for failed < 2 {
			_, n, _ := d.SampleDoH(false)
			failed += n
			if time.Now().After(waitDeadline) {
				t.Fatalf("expected 2 recorded failures, got %d", failed)
			}
			time.Sleep(time.Millisecond)
		}
		if got := calls.Load(); got != 2 {
			t.Fatalf("expected 2 exchanges (leader + follower retry), got %d", got)
		}
		if ns.currentPool() != initial {
			t.Fatal("follower retry timeout prematurely rotated pool")
		}
		_, _, _, renewals := d.SampleDoHDiagnostics()
		if renewals != 0 {
			t.Fatalf("expected 0 renewals after follower retry timeout, got %d", renewals)
		}

		// A fresh independent query timeout after firstTimeout still rotates the pool.
		indepCtx, cancelIndep := context.WithTimeout(context.Background(), 200*time.Millisecond)
		defer cancelIndep()
		if _, _, err := c.QueryIP(indepCtx, "independent.invalid", fdns.IPOption{IPv4Enable: true}); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("independent query: %v", err)
		}
		waitDeadline = time.Now().Add(time.Second)
		for ns.currentPool() == initial {
			if time.Now().After(waitDeadline) {
				t.Fatal("independent consecutive timeout did not rotate pool")
			}
			time.Sleep(time.Millisecond)
		}
		_, _, _, renewals = d.SampleDoHDiagnostics()
		if renewals != 1 {
			t.Fatalf("expected 1 renewal after independent timeout, got %d", renewals)
		}
	})
}

func TestV2rayMDoHSampleLastMSMax(t *testing.T) {
	endpoint, _ := url.Parse("https://127.0.0.1/dns-query")
	r := NewDoHNameServer(endpoint, nil, true, false, false, 0, nil)
	d := &DNS{clients: []*Client{{server: r}}}
	hc := r.pool.client

	r.recordExchange(hc, time.Now().Add(-150*time.Millisecond), context.DeadlineExceeded)
	r.recordExchange(hc, time.Now().Add(-10*time.Millisecond), nil)
	ok, failed, ms := d.SampleDoH(false)
	if ok != 1 || failed != 1 || ms < 140 {
		t.Fatalf("SampleDoH = (ok=%d failed=%d ms=%d), want max latency >= 140ms", ok, failed, ms)
	}
	ok, failed, ms = d.SampleDoH(false)
	if ok != 0 || failed != 0 || ms != 0 {
		t.Fatalf("SampleDoH did not reset: (%d, %d, %d)", ok, failed, ms)
	}
}
