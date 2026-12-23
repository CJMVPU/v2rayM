package splithttp

import (
	"context"
	"crypto/sha256"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	xnet "github.com/xtls/xray-core/common/net"
	xruntime "github.com/xtls/xray-core/core/runtime"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/tls"
)

func TestV2rayMXHTTPRecoversWithoutTimingOutEstablishedStream(t *testing.T) {
	var mu sync.Mutex
	var first string
	const headerTimeout = 250 * time.Millisecond
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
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
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		time.Sleep(2 * headerTimeout)
		io.WriteString(w, "recovered")
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	defer server.Close()
	settings := &internet.MemoryStreamConfig{ProtocolName: "splithttp", ProtocolSettings: &Config{Mode: "stream-one"},
		SecurityType: "tls", SecuritySettings: &tls.Config{NextProtocol: []string{"h2"}}}
	pin := sha256.Sum256(server.Certificate().Raw)
	settings.SecuritySettings.(*tls.Config).PinnedPeerCertSha256 = [][]byte{pin[:]}
	dest, _ := xnet.ParseDestination("tcp:" + server.Listener.Addr().String())
	ctx := context.Background()
	rawDialer, err := NewDialer(ctx, settings)
	if err != nil {
		t.Fatal(err)
	}
	d := rawDialer.(*dialer)
	defer d.Close()
	client, _, err := d.getHTTPClient(ctx, dest, settings)
	if err != nil {
		t.Fatal(err)
	}
	c := client.(*DefaultDialerClient)
	if c.responseHeaderTimeout <= 0 {
		t.Fatal("no header deadline")
	}
	c.responseHeaderTimeout = headerTimeout
	read := func(c DialerClient) (string, error) {
		pr, pw := io.Pipe()
		defer pw.Close()
		rc, _, _, err := c.OpenStream(ctx, server.URL, "", pr, false)
		if err != nil {
			return "", err
		}
		defer rc.Close()
		b, err := io.ReadAll(rc)
		return string(b), err
	}
	if _, err := read(c); err == nil || !c.IsClosed() {
		t.Fatalf("stalled pool was not retired: %v", err)
	}
	next, _, err := d.getHTTPClient(ctx, dest, settings)
	if err != nil {
		t.Fatal(err)
	}
	if c == next {
		t.Fatal("stalled client reused")
	}
	next.(*DefaultDialerClient).responseHeaderTimeout = headerTimeout
	if got, err := read(next); err != nil || got != "recovered" {
		t.Fatalf("healthy long stream: %q %v", got, err)
	}
	if next.IsClosed() {
		t.Fatal("closing a healthy stream retired the client")
	}
}

func TestV2rayMXHTTPBoundsTLSHandshake(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	drained := make(chan error, 1)
	go func() {
		conn, err := listener.Accept()
		if err == nil {
			defer conn.Close()
			conn.SetReadDeadline(time.Now().Add(20 * time.Second))
			_, err = io.Copy(io.Discard, conn)
		}
		drained <- err
	}()
	dest, _ := xnet.ParseDestination("tcp:" + listener.Addr().String())
	client := createHTTPClient(context.Background(), dest, &internet.MemoryStreamConfig{ProtocolName: "splithttp", ProtocolSettings: &Config{Mode: "stream-one"}, SecurityType: "tls", SecuritySettings: &tls.Config{NextProtocol: []string{"h2"}}}, nil)
	rc, _, _, err := client.OpenStream(context.Background(), "https://"+listener.Addr().String(), "", nil, false)
	if err == nil {
		defer rc.Close()
		_, err = io.ReadAll(rc)
	}
	if err == nil || !client.IsClosed() {
		t.Fatalf("TLS stall did not release client: %v", err)
	}
	if err := <-drained; err != nil {
		t.Fatalf("peer did not observe socket closure: %v", err)
	}
}

func TestV2rayMReusedStreamQuarantinedThenRetired(t *testing.T) {
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/slow" {
			<-r.Context().Done()
			return
		}
		io.WriteString(w, "ok")
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	defer server.Close()
	settings := &internet.MemoryStreamConfig{ProtocolName: "splithttp", ProtocolSettings: &Config{Mode: "stream-one"}, SecurityType: "tls", SecuritySettings: &tls.Config{NextProtocol: []string{"h2"}}}
	pin := sha256.Sum256(server.Certificate().Raw)
	settings.SecuritySettings.(*tls.Config).PinnedPeerCertSha256 = [][]byte{pin[:]}
	dest, _ := xnet.ParseDestination("tcp:" + server.Listener.Addr().String())
	owner := xruntime.NewInstance(context.Background())
	ctx := owner.Ctx
	rawDialer, err := NewDialer(ctx, settings)
	if err != nil {
		t.Fatal(err)
	}
	d := rawDialer.(*dialer)
	defer d.Close()
	client, x, err := d.getHTTPClient(ctx, dest, settings)
	if err != nil {
		t.Fatal(err)
	}
	c := client.(*DefaultDialerClient)
	c.reuseTimeout = 400 * time.Millisecond
	c.slowAfter = 25 * time.Millisecond
	read := func(path string) error {
		rc, _, _, err := c.OpenStream(ctx, server.URL+path, "", nil, false)
		if err != nil {
			return err
		}
		defer rc.Close()
		_, err = io.ReadAll(rc)
		return err
	}
	if err := read("/ok"); err != nil {
		t.Fatal(err)
	}
	recordPoolMax(&c.health.dialMS, 9000)
	recordPoolMax(&c.health.dialMS, 1)
	recordPoolMax(&c.health.tlsMS, 8000)
	if s := SamplePools(owner, false); s.OK != 1 || s.Fresh != 1 || s.Reused != 0 || s.DialMS != 9000 || s.TLSMS != 8000 {
		t.Fatalf("bad first sample %+v", s)
	}
	failed := make(chan error, 1)
	go func() { failed <- read("/slow") }()
	deadline := time.Now().Add(300 * time.Millisecond)
	for c.suspect.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if c.suspect.Load() != 1 || c.IsClosed() {
		t.Fatal("expected live quarantine")
	}
	other := &XmuxClient{XmuxConn: &DefaultDialerClient{}, leftUsage: -1}
	other.LeftRequests.Store(10)
	other.AddRunning()
	m := &XmuxManager{health: c.health, xmuxClients: []*XmuxClient{x, other}}
	if m.GetXmuxClient(ctx) != other {
		t.Fatal("slow client reused")
	}
	if err := <-failed; err == nil || !c.IsClosed() {
		t.Fatal("stalled reuse survived")
	}
	if s := SamplePools(owner, false); s.OK != 0 || s.Failed != 1 || s.Fresh != 0 || s.Reused != 1 || s.Slow != 1 || s.Timeouts != 1 || s.DialMS != 0 || s.TLSMS != 0 {
		t.Fatalf("unexpected sample %+v", s)
	}
	fresh, lease, err := d.getHTTPClient(ctx, dest, settings)
	if err != nil {
		t.Fatal(err)
	}
	lease.AddRunning()
	SamplePools(new(xruntime.Instance), true)
	if lease.NotUsed.Load() {
		t.Fatal("wrong owner drained")
	}
	SamplePools(owner, true)
	if !lease.NotUsed.Load() || fresh.IsClosed() {
		t.Fatal("active stream interrupted")
	}
	if again, _, err := d.getHTTPClient(ctx, dest, settings); err != nil || again == fresh {
		t.Fatalf("old pool reused after wake: %v", err)
	}
	lease.DoneRunning()
	if !fresh.IsClosed() {
		t.Fatal("idle transport leaked")
	}
}

func TestV2rayMXmuxAgeAndCountDrainActiveRequests(t *testing.T) {
	for _, age := range []bool{true, false} {
		m := NewXmuxManager(XmuxConfig{MaxConnections: &RangeConfig{From: 1, To: 1}}, func() XmuxConn { return &DefaultDialerClient{client: &http.Client{}} })
		old := m.GetXmuxClient(context.Background())
		old.AddRunning()
		if age {
			old.UnreusableAt = time.Now().Add(-time.Second)
		} else {
			old.LeftRequests.Store(0)
		}
		if fresh := m.GetXmuxClient(context.Background()); fresh == old || old.XmuxConn.IsClosed() {
			t.Fatal("active stream killed or expired client reused")
		}
		old.DoneRunning()
		if !old.XmuxConn.IsClosed() {
			t.Fatal("old pool was not drained")
		}
	}
}

// Age the leases deterministically while a long stream stays open across
// 48 hours of ten-minute rotations. No wall-clock sleeps or remote endpoints.
func TestV2rayMXmuxTwoDayLeaseChurn(t *testing.T) {
	m := NewXmuxManager(XmuxConfig{MaxConnections: &RangeConfig{From: 1, To: 1}}, func() XmuxConn { return &DefaultDialerClient{client: &http.Client{}} })
	ctx := context.Background()
	old := m.GetXmuxClient(ctx)
	old.AddRunning()
	current := old
	for generation := 0; generation < 48*6; generation++ {
		current.LeftRequests.Store(600)
		current.UnreusableAt = time.Now().Add(10 * time.Minute)
		for i := 0; i < 300; i++ {
			lease := m.GetXmuxClient(ctx)
			if lease != current {
				t.Fatal("premature rotation", generation, i)
			}
			lease.AddRunning()
			lease.LeftRequests.Add(-1)
			lease.DoneRunning()
		}
		if generation%2 == 0 {
			current.UnreusableAt = time.Now().Add(-time.Second)
		} else {
			current.LeftRequests.Store(0)
		}
		next := m.GetXmuxClient(ctx)
		if next == current || old.XmuxConn.IsClosed() || (generation > 0 && !current.XmuxConn.IsClosed()) {
			t.Fatal("retention mismatch", generation)
		}
		current = next
	}
	old.DoneRunning()
	if !old.XmuxConn.IsClosed() {
		t.Fatal("drained connection remained open")
	}
}
