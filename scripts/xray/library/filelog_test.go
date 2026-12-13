//go:build darwin

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestV2rayMFileRotation(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "guiLogs")
	os.Mkdir(dir, 0700)
	now := time.Now()
	old := filepath.Join(dir, "Verror_2000-01-01.txt")
	os.WriteFile(old, []byte("old"), 0600)
	os.Chtimes(old, now, now.Add(-8*24*time.Hour))
	other := filepath.Join(dir, "notes.txt")
	os.WriteFile(other, []byte("keep"), 0600)
	os.Symlink(other, filepath.Join(dir, "Verror_2001-01-01.txt"))
	s := &logStore{active: make(map[string]*rollingFile)}
	if err := s.maintain(dir, now); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(old); !os.IsNotExist(err) {
		t.Fatal("expired file survived")
	}
	a, b := s.acquire("Vaccess"), s.acquire("Verror")
	defer a.Close()
	defer b.Close()
	if err := b.writeAt(now, "still active\n"); err != nil {
		t.Fatal(err)
	}
	line := strings.Repeat("x", 16383) + "\n"
	for i := 0; i < 12000; i++ {
		if err := a.writeAt(now.Add(time.Duration(i)), line); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := os.Stat(b.path); err != nil {
		t.Fatal("active log deleted")
	}
	before := a.path
	if err := a.writeAt(now.Add(24*time.Hour), "next day\n"); err != nil || before == a.path {
		t.Fatal("midnight rollover", err)
	}
	files, _ := os.ReadDir(dir)
	var total int64
	for _, f := range files {
		if !f.Type().IsRegular() || !managedName.MatchString(f.Name()) {
			continue
		}
		info, _ := f.Info()
		if info.Size() > logFileLimit {
			t.Fatal("oversize", f.Name())
		}
		total += info.Size()
	}
	if total > logTotalLimit || total < 6*logFileLimit {
		t.Fatal("invalid total", total)
	}
	if value, _ := os.ReadFile(other); string(value) != "keep" {
		t.Fatal("changed unrelated file")
	}
	t.Logf("12000 x 16 KiB, retained %d bytes", total)
}

func TestV2rayMHealthTotalsPreserveInterleavedSamples(t *testing.T) {
	var totals healthTotals
	var sample healthSample
	sample.OK = 2
	totals.record(&sample, true)
	action := healthSample{DNSFailed: 3, DNSSingle: 1, DNSDual: 2, DNSJoined: 3, DNSRenewals: 4}
	action.Failed, action.HeaderMS = 4, 1234
	action.Fresh, action.Reused, action.Slow, action.Timeouts = 2, 8, 3, 1
	totals.record(&action, false)
	var next healthSample
	next.OK = 5
	totals.record(&next, true)
	if next.Failed != 4 || next.OK != 7 || next.DNSFailed != 3 || next.HeaderMS != 1234 {
		t.Fatalf("lost samples %+v", next)
	}
	var idle healthSample
	totals.record(&idle, true)
	if idle.DNSSingle != 1 || idle.DNSDual != 2 || idle.DNSJoined != 3 || idle.DNSRenewals != 4 {
		t.Fatal(idle)
	}
	if idle.Fresh != 2 || idle.Reused != 8 || idle.Slow != 3 || idle.Timeouts != 1 || idle.OK != 7 || idle.HeaderMS != 0 {
		t.Fatal(idle)
	}
}
