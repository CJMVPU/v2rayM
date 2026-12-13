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
	DNSOK, DNSFailed, DNSMS int64
	ProbeMS                 int
}

type servingCheck struct {
	cancel context.CancelFunc
	result chan int
}

// Protected by engine.Mutex. Never wait on the UI for a network response.
var activeCheck *servingCheck

func stopServingCheck() {
	if p := activeCheck; p != nil {
		p.cancel()
		<-p.result
		activeCheck = nil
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
}

// Flags: 1 drain XHTTP, 2 rotate DoH, 4 cancel the previous generation's check.
// A nil endpoint only samples. An empty endpoint never starts an external check.
//
//export V2rayMCoreHealth
func V2rayMCoreHealth(flags C.int, endpoint *C.char) *C.char {
	engine.Lock()
	defer engine.Unlock()
	if engine.instance == nil || diagnosticOnly {
		return nil
	}
	if flags&4 != 0 {
		stopServingCheck()
	}
	s := healthSample{}
	for _, instance := range []*core.Instance{engine.instance, engine.custom} {
		if instance == nil {
			continue
		}
		p := splithttp.SamplePools(instance, flags&1 != 0)
		s.OK += p.OK
		s.Failed += p.Failed
		s.Available += p.Available
		s.DialMS = max(s.DialMS, p.DialMS)
		s.TLSMS = max(s.TLSMS, p.TLSMS)
		s.HeaderMS = max(s.HeaderMS, p.HeaderMS)
		if d, ok := instance.GetFeature(dns.ClientType()).(dohSampler); ok {
			good, bad, ms := d.SampleDoH(flags&2 != 0)
			s.DNSOK += good
			s.DNSFailed += bad
			s.DNSMS = max(s.DNSMS, ms)
		}
	}
	if activeCheck != nil {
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
