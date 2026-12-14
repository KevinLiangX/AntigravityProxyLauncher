package handler

import (
	"errors"
	"io"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"
)

// Stream observability for passthrough SSE responses (streamGenerateContent).
//
// A forwarded stream used to be a black box: headers arrived, goproxy copied the
// body straight to the client, and the only trace of a bad ending was goproxy's
// own WARN ("Cannot write response from mitm'd client: unexpected EOF") on the
// process stderr. That line says a stream died; it does not say whether the
// death was a long silent gap (an idle timeout somewhere on the egress path) or
// a continuous generation the upstream capped by wall clock. Those two need
// opposite fixes, so every stream now reports its life:
//
//	[Gemini] stream start: /v1internal:streamGenerateContent status=200 reqBody=1063157 content-type="text/event-stream"
//	[Gemini] stream stall: /v1internal:streamGenerateContent silent=20.1s bytes=4231 chunks=3 lastChunk=20.1s ago
//	[Gemini] stream end: /v1internal:streamGenerateContent status=200 bytes=4231 chunks=3 dur=61.2s maxGap=59.8s lastChunk=0.2s state=broken err="unexpected EOF"
//
// Reading the lines:
//   - stall lines are the "network is bad / upstream went quiet" signal. One
//     stall that recovers is a slow hop; a stall that runs until `stream end`
//     with state=broken is what the IDE reports as a stream it never finishes.
//   - broken + `lastChunk` (the silence after the final chunk) at whatever limit
//     the egress path enforces: the stream stopped generating, stayed silent
//     long enough to look idle, and a hop on that path closed the connection.
//     This is the dominant failure and `lastChunk` is its signature — NOT
//     `maxGap`, because the silence that gets a stream dropped happens after the
//     last chunk, where no gap is ever measured. When the same silence shows up
//     on every failure while `maxGap` stays small, the generation itself was
//     healthy and the link has a fixed idle cap: test another node or direct.
//   - broken + maxGap small + tail short + many chunks: data flowed until the
//     upstream cut it (per-request wall-clock cap on the endpoint).
//   - broken + bytes ≈ 0: the body died right after the headers.
//   - state=clean: the stream finished normally; `dur` is the real generation
//     time, which is what a healthy (but slow) link looks like.
//
// Setting the marker file additionally saves the raw SSE bytes (capped):
//
//	touch ~/.config/antigravity/dump_stream
//	# reproduce, then:
//	ls -t ~/.config/antigravity/stream_dump | head
//
// The dump is diagnostic-only: it never modifies the stream and is inert unless
// the marker exists. Remove the marker (and the directory) to stop.

const (
	streamDumpMarkerName = "dump_stream"
	streamDumpDirName    = "stream_dump"
	streamDumpMaxBytes   = 8 << 20

	// streamStallProbeEvery is how often an idle stream is inspected.
	streamStallProbeEvery = 5 * time.Second

	// streamStallWarnAfter is the silence length that earns a stall line. Gemini
	// sends no keepalive between chunks, so a long tool-call argument can go
	// quiet for a while; 15s of silence is already worth knowing about, and
	// anything near a minute is what gets connections dropped.
	streamStallWarnAfter = 15 * time.Second

	// streamIdleSuspectAfter is the silence length that makes a broken stream an
	// idle kill rather than a plain transport failure.
	//
	// Twice the stall warning: below it, a slow hop is still the better
	// explanation; above it, the stream has been silent long enough that a
	// fixed idle cap on the egress path is the thing to look at. Measured on the
	// 2026/12/06 log, the real failures landed at 50.07s ± 0.55s over 36 broken
	// streams, spread over three different models — the cap belongs to the path,
	// not to the model, and it is nowhere near the 15s a slow hop looks like.
	streamIdleSuspectAfter = 2 * streamStallWarnAfter
)

// watchStream wraps a live response body so its lifetime is measurable.
// reqBytes is the replayed request size, logged so a huge history is obvious.
func watchStream(tag, path, contentType string, status, reqBytes int, body io.ReadCloser) io.ReadCloser {
	now := time.Now()
	w := &streamWatch{
		tag:       tag,
		path:      path,
		status:    status,
		reqBytes:  reqBytes,
		ctype:     contentType,
		body:      body,
		started:   now,
		last:      now,
		lastBegun: now,
	}
	w.dump = openStreamDump(path)
	log.Printf("[%s] stream start: %s status=%d reqBody=%d content-type=%q",
		tag, path, status, reqBytes, contentType)
	w.timer = time.AfterFunc(streamStallProbeEvery, w.probe)
	return w
}

type streamWatch struct {
	tag      string
	path     string
	status   int
	reqBytes int
	ctype    string
	dump     *os.File

	body    io.ReadCloser
	started time.Time
	last    time.Time
	bytes   int64
	chunks  int
	maxGap  time.Duration

	// lastBegun is the start of the current silence; stalled records that the
	// current silence has already been reported, so one stall logs once.
	lastBegun time.Time
	stalled   bool

	mu       sync.Mutex
	timer    *time.Timer
	finished bool
}

func (w *streamWatch) Read(p []byte) (int, error) {
	n, err := w.body.Read(p)
	if n > 0 {
		now := time.Now()
		w.mu.Lock()
		if gap := now.Sub(w.last); gap > w.maxGap {
			w.maxGap = gap
		}
		w.last = now
		w.lastBegun = now
		w.stalled = false
		w.bytes += int64(n)
		w.chunks++
		dumpable := w.dump != nil && w.bytes <= streamDumpMaxBytes
		dump := w.dump
		w.mu.Unlock()
		if dumpable {
			_, _ = dump.Write(p[:n])
		}
	}
	if err != nil {
		w.finish(err)
	}
	return n, err
}

func (w *streamWatch) Close() error {
	w.finish(nil)
	return w.body.Close()
}

// probe reports a stream that has gone quiet. Re-arms itself until the stream
// ends, so a link that dies without an EOF keeps producing evidence instead of
// looking like a hang.
func (w *streamWatch) probe() {
	w.mu.Lock()
	if w.finished {
		w.mu.Unlock()
		return
	}
	silent := time.Since(w.last)
	report := silent >= streamStallWarnAfter && !w.stalled
	if report {
		w.stalled = true
	}
	bytes, chunks, dur := w.bytes, w.chunks, time.Since(w.started)
	w.mu.Unlock()

	if report {
		log.Printf("[%s] stream stall: %s silent=%v bytes=%d chunks=%d elapsed=%v",
			w.tag, w.path, silent.Round(10*time.Millisecond), bytes, chunks,
			dur.Round(10*time.Millisecond))
	}

	w.mu.Lock()
	if !w.finished {
		w.timer = time.AfterFunc(streamStallProbeEvery, w.probe)
	}
	w.mu.Unlock()
}

// finish logs the stream's fate exactly once, whichever of Read/Close lands
// first (goproxy closes the body after the copy, but an aborted read may not
// reach Close at all).
func (w *streamWatch) finish(err error) {
	w.mu.Lock()
	if w.finished {
		w.mu.Unlock()
		return
	}
	w.finished = true
	if w.timer != nil {
		w.timer.Stop()
	}
	if w.dump != nil {
		_ = w.dump.Close()
		w.dump = nil
	}
	bytes, chunks, maxGap := w.bytes, w.chunks, w.maxGap
	// tail is the silence after the last chunk. A stream that stops generating
	// and is then dropped never records a long maxGap — the silence sits after
	// the final read, where no gap is measured — so this is the number that
	// identifies an idle kill, and the only one worth classifying on.
	tail := time.Since(w.last)
	silence := max(maxGap, tail)
	dur := time.Since(w.started)
	w.mu.Unlock()

	state := "clean"
	detail := ""
	if err != nil && !errors.Is(err, io.EOF) {
		state = "broken"
		detail = err.Error()
	}
	log.Printf("[%s] stream end: %s status=%d reqBody=%d bytes=%d chunks=%d dur=%v maxGap=%v lastChunk=%v state=%s err=%q",
		w.tag, w.path, w.status, w.reqBytes, bytes, chunks,
		dur.Round(10*time.Millisecond),
		maxGap.Round(10*time.Millisecond),
		tail.Round(10*time.Millisecond),
		state, detail)

	switch {
	case state == "clean" && w.status >= 400:
		log.Printf("[%s] stream diagnosis: upstream answered %d on a streaming path — the client reports this as a model failure; check the model's entitlement/quota before blaming the link",
			w.tag, w.status)
	case state == "clean":
		return
	case bytes == 0:
		log.Printf("[%s] stream diagnosis: body ended before any chunk was forwarded", w.tag)
	case silence >= streamIdleSuspectAfter:
		log.Printf("[%s] stream diagnosis: %v without a byte before the connection was closed (longest inter-chunk gap %v, %d chunks) — an idle cap on the egress path is the first suspect: this link drops silent streams at a fixed limit, and a request that thinks for longer than that can never finish (switch node or connect directly)",
			w.tag, tail.Round(time.Second), maxGap.Round(time.Second), chunks)
	case chunks > 10:
		log.Printf("[%s] stream diagnosis: data flowed for %v (maxGap %v) before the upstream cut it — suspect a per-request wall-clock cap on the endpoint",
			w.tag, dur.Round(time.Second), maxGap.Round(time.Second))
	default:
		log.Printf("[%s] stream diagnosis: short stream (%d chunks in %v) ended with %q after only %v of silence — no idle signature, treat as a transport failure",
			w.tag, chunks, dur.Round(time.Second), detail, tail.Round(time.Second))
	}
}

// openStreamDump creates the per-request SSE capture file when the marker
// exists. Returns nil otherwise, so the hot path stays allocation-free.
func openStreamDump(path string) *os.File {
	dir := antigravityConfigDir()
	if dir == "" {
		return nil
	}
	if _, err := os.Stat(filepath.Join(dir, streamDumpMarkerName)); err != nil {
		return nil
	}
	dumpDir := filepath.Join(dir, streamDumpDirName)
	if err := os.MkdirAll(dumpDir, 0o755); err != nil {
		return nil
	}
	name := rpcDumpFileName(path) + "-" + strconv.FormatInt(time.Now().UnixNano(), 10) + ".sse"
	f, err := os.Create(filepath.Join(dumpDir, name))
	if err != nil {
		return nil
	}
	return f
}

var _ io.ReadCloser = (*streamWatch)(nil)
