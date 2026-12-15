//go:build darwin

package main

import "C"

import (
	"context"
	"encoding/json"
	"net/url"

	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/features/dns"
	"github.com/xtls/xray-core/features/outbound"
	"github.com/xtls/xray-core/transport/internet/splithttp"
)

// Only the serving instance is sampled. No new diagnostic graph, system DNS,
// URLSession, direct fallback or redirect is used for the end-to-end check.
type healthSample struct {
	splithttp.PoolSample
	DNSOK, DNSFailed, DNSMS                    int64
	DNSSingle, DNSDual, DNSJoined, DNSRenewals int64
	ProbeMS                                    int
}

// Totals belong to the serving generation and survive interleaved pool actions.
// A probe result is consumed exclusively by a read, never by a rotate command.
type healthTotals struct {
	single, dual, joined, renewals int64
	ok, failed, dnsOK, dnsFailed   int64
	fresh, reused, slow, timeouts  int64
	dial, tls, header, dns         int64
}

var totals healthTotals

func (t *healthTotals) record(s *healthSample, read bool) {
	t.fresh += s.Fresh
	t.reused += s.Reused
	t.slow += s.Slow
	t.timeouts += s.Timeouts
	s.Fresh, s.Reused, s.Slow, s.Timeouts = t.fresh, t.reused, t.slow, t.timeouts
	t.ok += s.OK
	t.failed += s.Failed
	t.dnsOK += s.DNSOK
	t.dnsFailed += s.DNSFailed
	t.single += s.DNSSingle
	t.dual += s.DNSDual
	t.joined += s.DNSJoined
	t.renewals += s.DNSRenewals
	s.DNSSingle, s.DNSDual, s.DNSJoined, s.DNSRenewals = t.single, t.dual, t.joined, t.renewals
	t.dial = max(t.dial, s.DialMS)
	t.tls = max(t.tls, s.TLSMS)
	t.header = max(t.header, s.HeaderMS)
	t.dns = max(t.dns, s.DNSMS)
	s.OK, s.Failed, s.DNSOK, s.DNSFailed = t.ok, t.failed, t.dnsOK, t.dnsFailed
	s.DialMS, s.TLSMS, s.HeaderMS, s.DNSMS = t.dial, t.tls, t.header, t.dns
	if read {
		t.dial, t.tls, t.header, t.dns = 0, 0, 0, 0
	}
}

type servingCheck struct {
	cancel context.CancelFunc
	result chan int
}

// Protected by engine.Mutex. Never wait on the UI for a network response.
var activeCheck *servingCheck

func detachServingCheckLocked() *servingCheck {
	p := activeCheck
	if p != nil {
		p.cancel()
		activeCheck = nil
	}
	return p
}

func stopServingCheck() {
	if p := detachServingCheckLocked(); p != nil {
		<-p.result
	}
}

func startServingCheck(instance *core.Instance, endpoint string) {
	target, err := url.Parse(endpoint)
	if err != nil || target.Scheme != "https" || target.Hostname() == "" || target.User != nil || activeCheck != nil {
		return
	}
	manager, ok := instance.GetFeature(outbound.ManagerType()).(outbound.Manager)
	if !ok {
		return
	}
	handler := manager.GetHandler("proxy")
	if handler == nil {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	check := &servingCheck{cancel, make(chan int, 1)}
	activeCheck = check
	p := &diagnostic{ctx: ctx, instance: instance, tag: "proxy", handlers: map[string]outbound.Handler{"proxy": handler}}
	go func() {
		defer cancel()
		result, err := p.httpProbe(probeRequest{Action: "health-load", URL: target.String()}, "proxy")
		if err != nil {
			check.result <- -1
			return
		}
		check.result <- result.Delay
	}()
}

type dohSampler interface {
	SampleDoH(bool) (int64, int64, int64)
	SampleDoHDiagnostics() (int64, int64, int64, int64)
}

// Flags: 1 drain XHTTP, 2 rotate DoH, 4 cancel the previous generation's check.
// Only flags=0 and a nil endpoint consumes pending probe/timing results.
//
//export V2rayMCoreHealth
func V2rayMCoreHealth(flags C.int, endpoint *C.char) *C.char {
	if flags&4 != 0 {
		engine.Lock()
		prev := detachServingCheckLocked()
		engine.Unlock()
		if prev != nil {
			<-prev.result
		}
	}
	engine.Lock()
	defer engine.Unlock()
	if engine.instance == nil || diagnosticOnly {
		return nil
	}
	s := healthSample{}
	for _, instance := range []*core.Instance{engine.instance, engine.custom} {
		if instance == nil {
			continue
		}
		p := splithttp.SamplePools(instance, flags&1 != 0)
		s.Fresh += p.Fresh
		s.Reused += p.Reused
		s.Slow += p.Slow
		s.Timeouts += p.Timeouts
		s.OK += p.OK
		s.Failed += p.Failed
		s.Available += p.Available
		s.DialMS = max(s.DialMS, p.DialMS)
		s.TLSMS = max(s.TLSMS, p.TLSMS)
		s.HeaderMS = max(s.HeaderMS, p.HeaderMS)
		if d, ok := instance.GetFeature(dns.ClientType()).(dohSampler); ok {
			good, bad, ms := d.SampleDoH(flags&2 != 0)
			single, dual, joined, renewals := d.SampleDoHDiagnostics()
			s.DNSSingle += single
			s.DNSDual += dual
			s.DNSJoined += joined
			s.DNSRenewals += renewals
			s.DNSOK += good
			s.DNSFailed += bad
			s.DNSMS = max(s.DNSMS, ms)
		}
	}
	read := flags == 0 && endpoint == nil
	totals.record(&s, read)
	if read && activeCheck != nil {
		select {
		case s.ProbeMS = <-activeCheck.result:
			activeCheck = nil
		default:
		}
	}
	if endpoint != nil {
		startServingCheck(engine.instance, C.GoString(endpoint))
	}
	data, _ := json.Marshal(s)
	return C.CString(string(data))
}
