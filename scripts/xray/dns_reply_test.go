package dns

import (
	"context"
	"net"
	"testing"

	fdns "github.com/xtls/xray-core/app/dns/types"
	"github.com/xtls/xray-core/common/buf"
	"golang.org/x/net/dns/dnsmessage"
)

type testResolver struct {
	fdns.Client
	err error
}

func (r testResolver) LookupIP(context.Context, string, fdns.IPOption) ([]net.IP, uint32, error) {
	return nil, 0, r.err
}

type replyCapture struct {
	msg    dnsmessage.Message
	writes int
}

func (w *replyCapture) WriteMessage(b *buf.Buffer) error {
	defer b.Release()
	w.writes++
	return w.msg.Unpack(b.Bytes())
}

func TestV2rayMDNSFailureReply(t *testing.T) {
	for _, qt := range []dnsmessage.Type{dnsmessage.TypeA, dnsmessage.TypeAAAA} {
		for _, test := range []struct {
			err  error
			code dnsmessage.RCode
		}{
			{context.DeadlineExceeded, dnsmessage.RCodeServerFailure},
			{context.Canceled, dnsmessage.RCodeServerFailure},
			{fdns.ErrEmptyResponse, dnsmessage.RCodeSuccess},
			{nil, dnsmessage.RCodeSuccess},
			{fdns.RCodeError(dnsmessage.RCodeNameError), dnsmessage.RCodeNameError},
			{fdns.RCodeError(dnsmessage.RCodeRefused), dnsmessage.RCodeRefused},
		} {
			h := Handler{client: testResolver{err: test.err}}
			var w replyCapture
			h.handleIPQuery(context.Background(), 42, qt, "fixture.invalid.", &w, nil)
			m := w.msg
			if w.writes != 1 || m.ID != 42 || !m.Response || m.RCode != test.code || len(m.Questions) != 1 || m.Questions[0].Type != qt || len(m.Answers) != 0 {
				t.Fatal(test.err, m)
			}
		}
	}
}
