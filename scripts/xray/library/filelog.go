//go:build darwin

package main

import "C"

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"sync"
	"syscall"
	"time"

	applog "github.com/xtls/xray-core/app/log"
	corelog "github.com/xtls/xray-core/common/log"
)

const (
	logFileLimit  = 16 << 20
	logTotalLimit = 128 << 20
	logLifetime   = 7 * 24 * time.Hour
)

var managedName = regexp.MustCompile(`^(Vaccess|Verror)_[0-9]{4}-[0-9]{2}-[0-9]{2}(_[0-9]+)?\.txt$`)
var fileLogs = logStore{active: make(map[string]*rollingFile)}

// Only Swift can enroll the application's private directory. A custom Xray
// configuration cannot enroll another directory by choosing a similar filename.
type logStore struct {
	sync.Mutex
	root   string
	active map[string]*rollingFile
	total  int64
}
type rollingFile struct {
	store      *logStore
	kind, path string
	file       *os.File
	size       int64
	users      int
	buf        []byte
}

func (s *logStore) prune(now time.Time, reserve int64) error {
	entries, err := os.ReadDir(s.root)
	if err != nil {
		return err
	}
	var candidates []os.FileInfo
	var total int64
	for _, e := range entries {
		if !managedName.MatchString(e.Name()) || !e.Type().IsRegular() {
			continue
		}
		info, err := e.Info()
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return err
		}
		if !info.Mode().IsRegular() {
			continue
		}
		total += info.Size()
		open := false
		for _, w := range s.active {
			if w.file != nil && filepath.Base(w.path) == info.Name() {
				open = true
				break
			}
		}
		if !open {
			candidates = append(candidates, info)
		}
	}
	sort.SliceStable(candidates, func(i, j int) bool { return candidates[i].ModTime().Before(candidates[j].ModTime()) })
	for _, f := range candidates {
		if total+reserve <= logTotalLimit && now.Sub(f.ModTime()) <= logLifetime {
			break
		}
		if err := os.Remove(filepath.Join(s.root, f.Name())); err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return err
		}
		total -= f.Size()
	}
	s.total = total
	if total+reserve > logTotalLimit {
		return errors.New("managed log directory full")
	}
	return nil
}

func (s *logStore) maintain(dir string, now time.Time) error {
	s.Lock()
	defer s.Unlock()
	if !filepath.IsAbs(dir) || filepath.Base(dir) != "guiLogs" || filepath.Clean(dir) != dir {
		return os.ErrInvalid
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return os.ErrInvalid
	}
	if s.root != dir && len(s.active) > 0 {
		return errors.New("another log directory is active")
	}
	s.root = dir
	for _, w := range s.active {
		if w.file != nil && w.path != w.filename(now) {
			if err := w.closeFile(); err != nil {
				return err
			}
		}
	}
	return s.prune(now, 0)
}

//export V2rayMCoreMaintainLogs
func V2rayMCoreMaintainLogs(path *C.char) C.int {
	if path == nil || fileLogs.maintain(C.GoString(path), time.Now()) != nil {
		return 0
	}
	return 1
}

func (w *rollingFile) filename(now time.Time) string {
	return filepath.Join(w.store.root, w.kind+"_"+now.Format("2006-01-02")+".txt")
}
func (w *rollingFile) closeFile() error {
	if w.file == nil {
		return nil
	}
	f := w.file
	w.file = nil
	return f.Close()
}
func (w *rollingFile) ensure(now time.Time, incoming int64) error {
	path := w.filename(now)
	if w.file != nil && (w.path != path || w.size+incoming > logFileLimit) {
		if err := w.closeFile(); err != nil {
			return err
		}
	}
	if w.file != nil {
		return nil
	}
	if info, err := os.Lstat(path); err == nil {
		if !info.Mode().IsRegular() {
			return os.ErrInvalid
		}
		if info.Size()+incoming > logFileLimit {
			next := fmt.Sprintf("%s_%d.txt", path[:len(path)-4], now.UnixNano())
			if _, err := os.Lstat(next); !os.IsNotExist(err) {
				return os.ErrExist
			}
			if err := os.Rename(path, next); err != nil {
				return err
			}
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY|os.O_CREATE|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	info, err := f.Stat()
	if err != nil {
		f.Close()
		return err
	}
	w.path, w.file, w.size = path, f, info.Size()
	if err := w.store.prune(now, incoming); err != nil {
		w.closeFile()
		return err
	}
	return nil
}
func (w *rollingFile) Write(line string) error {
	w.store.Lock()
	defer w.store.Unlock()
	return w.writeAt(time.Now(), line)
}
func (w *rollingFile) writeAt(now time.Time, line string) error {
	w.buf = now.AppendFormat(w.buf[:0], "2006/01/02 15:04:05.000000 ")
	length := int64(len(w.buf) + len(line))
	if length > logFileLimit {
		return io.ErrShortBuffer
	}
	if err := w.ensure(now, length); err != nil {
		return err
	}
	if w.store.total+length > logTotalLimit {
		if err := w.store.prune(now, length); err != nil {
			return err
		}
	}
	w.buf = append(w.buf, line...)
	n, err := w.file.Write(w.buf)
	w.size += int64(n)
	w.store.total += int64(n)
	return err
}
func (w *rollingFile) Close() error {
	w.store.Lock()
	defer w.store.Unlock()
	w.users--
	if w.users > 0 {
		return nil
	}
	delete(w.store.active, w.kind)
	return w.closeFile()
}

func (s *logStore) acquire(kind string) *rollingFile {
	w := s.active[kind]
	if w == nil {
		w = &rollingFile{store: s, kind: kind}
		s.active[kind] = w
	}
	w.users++
	return w
}

type discardWriter struct{}

func (discardWriter) Write(string) error { return nil }
func (discardWriter) Close() error       { return nil }

func (s *logStore) handler(_ applog.LogType, options applog.HandlerCreatorOptions) (corelog.Handler, error) {
	s.Lock()
	defer s.Unlock()
	path := options.Path
	match := managedName.FindStringSubmatch(filepath.Base(path))
	if s.root == "" || filepath.Dir(path) != s.root || match == nil || match[2] != "" {
		creator, err := corelog.CreateFileLogWriter(path)
		if err != nil {
			return nil, err
		}
		return corelog.NewLogger(creator), nil
	}
	kind, dir := match[1], s.root
	// Fail startup on permission errors, even if no messages are written.
	file, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY|os.O_CREATE|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	if err := file.Close(); err != nil {
		return nil, err
	}
	return corelog.NewLogger(func() corelog.Writer {
		s.Lock()
		defer s.Unlock()
		if s.root != dir {
			return discardWriter{}
		}
		return s.acquire(kind)
	}), nil
}

func init() {
	applog.HandlerCreators[applog.LogType_File] = fileLogs.handler
}
