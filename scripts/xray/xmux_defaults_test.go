package conf_test

import (
	"encoding/json"
	"testing"

	"github.com/xtls/xray-core/infra/conf"
	"github.com/xtls/xray-core/transport/internet/splithttp"
)

func TestV2rayMXmuxDefaultsRespectOverrides(t *testing.T) {
	for _, tc := range []struct {
		input string
		want  [5]int32
	}{
		{`{"mode":"stream-one"}`, [5]int32{6, 300, 600, 600, 1200}},
		{`{"extra":{"xmux":{"maxConnections":2,"hMaxRequestTimes":"88-99","hMaxReusableSecs":"100-150"}}}`, [5]int32{2, 88, 99, 100, 150}},
		{`{"xmux":{"maxConcurrency":8}}`, [5]int32{}},
	} {
		var c conf.SplitHTTPConfig
		if err := json.Unmarshal([]byte(tc.input), &c); err != nil {
			t.Fatal(err)
		}
		config, err := c.Build()
		if err != nil {
			t.Fatal(err)
		}
		x := config.(*splithttp.Config).Xmux
		if got := [5]int32{x.MaxConnections.To, x.HMaxRequestTimes.From, x.HMaxRequestTimes.To, x.HMaxReusableSecs.From, x.HMaxReusableSecs.To}; got != tc.want {
			t.Fatalf("%s: %v", tc.input, got)
		}
	}
}
