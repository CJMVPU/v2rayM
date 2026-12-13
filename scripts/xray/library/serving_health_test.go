package main

import (
	"crypto/sha256"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/xtls/xray-core/transport/internet/splithttp"
)

func TestV2rayMServingHealthFlow(t *testing.T) {
	received := make(chan string, 4)
	s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Error("not h2")
		}
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		received <- r.RemoteAddr
		// Terminate the fixture without forwarding the inner TLS request anywhere.
		time.Sleep(time.Millisecond * 75)
	}))
	s.EnableHTTP2 = true
	s.StartTLS()
	defer s.Close()
	pin := sha256.Sum256(s.Certificate().Raw)
	config := fmt.Sprintf(`{"log":{"loglevel":"none"},"outbounds":[{"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":"127.0.0.1","port":%d,"users":[{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","encryption":"none"}]}]},"streamSettings":{"security":"tls","tlsSettings":{"pinnedPeerCertSha256":"%x","alpn":["h2"]},"network":"xhttp","xhttpSettings":{"mode":"stream-one","extra":{"xmux":{"maxConnections":1}}}}}]}`, s.Listener.Addr().(*net.TCPAddr).Port, pin)
	if err := start(config, t.TempDir(), -1, "", true); err != nil {
		t.Fatal(err)
	}
	defer V2rayMCoreStop()
	var first string
	for i := 0; i < 3; i++ {
		startServingCheck(engine.instance, "https://127.0.0.1:1/")
		select {
		case addr := <-received:
			if i == 0 {
				first = addr
			}
			if i == 1 && first != addr {
				t.Fatal("no reuse")
			}
			if i == 2 && first == addr {
				t.Fatal("stale reuse after wake")
			}
		case <-time.After(3 * time.Second):
			t.Fatal("check did not traverse proxy")
		}
		if v := <-activeCheck.result; v != -1 {
			t.Fatal("expected failed inner TLS probe")
		}
		activeCheck = nil
		sample := splithttp.SamplePools(engine.instance, i == 1)
		if sample.OK != 1 || sample.Available != 1 {
			t.Fatalf("missing owner-scoped result %+v", sample)
		}
	}
}
