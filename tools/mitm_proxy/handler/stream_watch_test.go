package handler

import (
	"bytes"
	"errors"
	"io"
	"log"
	"strings"
	"testing"
	"time"
)

// streamReader yields the given chunks (one per Read), then ends with term.
type streamReader struct {
	chunks [][]byte
	term   error
}

func (s *streamReader) Read(p []byte) (int, error) {
	if len(s.chunks) == 0 {
		return 0, s.term
	}
	n := copy(p, s.chunks[0])
	s.chunks = s.chunks[1:]
	return n, nil
}

func (s *streamReader) Close() error { return nil }

func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	buf := &bytes.Buffer{}
	prevWriter := log.Writer()
	prevFlags := log.Flags()
	log.SetOutput(buf)
	log.SetFlags(0)
	t.Cleanup(func() {
		log.SetOutput(prevWriter)
		log.SetFlags(prevFlags)
	})
	return buf
}

// A clean stream reports state=clean with its real duration and no diagnosis.
func TestWatchStreamCleanEnd(t *testing.T) {
	out := captureLog(t)
	w := watchStream("Gemini", "/v1internal:streamGenerateContent", "text/event-stream", 200, 1234,
		&streamReader{chunks: [][]byte{[]byte("data: a\n\n"), []byte("data: b\n\n")}, term: io.EOF})
	if _, err := io.ReadAll(w); err != nil {
		t.Fatalf("read: %v", err)
	}
	if err := w.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	got := out.String()
	for _, want := range []string{"stream start:", "reqBody=1234", "bytes=18", "chunks=2", "state=clean"} {
		if !strings.Contains(got, want) {
			t.Fatalf("log missing %q:\n%s", want, got)
		}
	}
	if strings.Contains(got, "stream diagnosis") {
		t.Fatalf("clean stream must not print a diagnosis:\n%s", got)
	}
}

// A truncated body reports state=broken, keeps the transport error, and points
// at the egress path when the stream died before any chunk arrived.
func TestWatchStreamBrokenBeforeFirstChunk(t *testing.T) {
	out := captureLog(t)
	w := watchStream("Gemini", "/v1internal:streamGenerateContent", "text/event-stream", 200, 42,
		&streamReader{term: errors.New("unexpected EOF")})
	if _, err := io.ReadAll(w); err == nil {
		t.Fatal("expected the transport error to surface")
	}
	got := out.String()
	for _, want := range []string{"state=broken", `err="unexpected EOF"`, "bytes=0", "stream diagnosis: body ended before any chunk"} {
		if !strings.Contains(got, want) {
			t.Fatalf("log missing %q:\n%s", want, got)
		}
	}
}

// Close alone (no read error) still emits exactly one end line.
func TestWatchStreamLogsOnce(t *testing.T) {
	out := captureLog(t)
	w := watchStream("Gemini", "/p", "text/event-stream", 200, 0,
		&streamReader{term: io.EOF})
	if err := w.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	_ = w.Close()
	if n := strings.Count(out.String(), "stream end:"); n != 1 {
		t.Fatalf("want 1 end line, got %d:\n%s", n, out.String())
	}
}

// replayBrokenStream drives a streamWatch through a fixed timeline instead of
// waiting for wall clock: data arrives in the first `dataFor`, the stream then
// stays silent for `tail`, and the connection dies with term.
//
// maxGap is what the gaps between those reads would have produced; tail is the
// silence after the final read, which the listener never sees as a gap.
func replayBrokenStream(t *testing.T, dataFor, maxGap, tail time.Duration, chunks int, bytes int64, term error) *streamWatch {
	t.Helper()
	w := watchStream("Gemini", "/v1internal:streamGenerateContent", "text/event-stream", 200, 1383831,
		&streamReader{term: term}).(*streamWatch)
	now := time.Now()
	w.mu.Lock()
	w.bytes, w.chunks, w.maxGap = bytes, chunks, maxGap
	w.started = now.Add(-(dataFor + tail))
	w.last = now.Add(-tail)
	w.mu.Unlock()
	w.finish(term)
	return w
}

// A stream that generated for a few seconds, then sat silent at the egress
// path's idle limit, must be reported as an idle kill — not as a generic
// transport failure. This is the 2026/12/06 failure, whose real numbers are
// hard-coded here: 4 chunks in 13s, silence of 49.99s, then "unexpected EOF".
//
// It used to fall through to the "short stream … transport failure" default
// because maxGap only measures gaps *between* chunks (5.1s here) and the
// silence that gets the stream dropped happens after the last one.
func TestWatchStreamTrailingSilenceIsIdleKill(t *testing.T) {
	out := captureLog(t)
	replayBrokenStream(t, 12990*time.Millisecond, 5100*time.Millisecond, 49990*time.Millisecond,
		4, 2757, errors.New("unexpected EOF"))
	got := out.String()
	for _, want := range []string{
		"state=broken",
		`err="unexpected EOF"`,
		"lastChunk=49.99s",
		"50s without a byte before the connection was closed",
		"idle cap on the egress path",
	} {
		if !strings.Contains(got, want) {
			t.Fatalf("log missing %q:\n%s", want, got)
		}
	}
	if strings.Contains(got, "treat as a transport failure") {
		t.Fatalf("an idle kill must not be labelled a plain transport failure:\n%s", got)
	}
}

// The same shape without the silence — bytes flowed and then the link broke —
// keeps the transport-failure reading, so the idle branch stays specific.
func TestWatchStreamBrokenWithoutSilence(t *testing.T) {
	out := captureLog(t)
	replayBrokenStream(t, 3*time.Second, 900*time.Millisecond, 200*time.Millisecond,
		4, 2757, errors.New("unexpected EOF"))
	got := out.String()
	if !strings.Contains(got, "no idle signature, treat as a transport failure") {
		t.Fatalf("want the transport-failure branch:\n%s", got)
	}
	if strings.Contains(got, "idle cap on the egress path") {
		t.Fatalf("no silence, no idle diagnosis:\n%s", got)
	}
}

// A stream that had been silent for minutes before the drop is the same idle
// kill, and must not be mistaken for the endpoint's wall-clock cap just because
// it happened to deliver more than ten reads.
func TestWatchStreamLongSilenceBeatsChunkCount(t *testing.T) {
	out := captureLog(t)
	replayBrokenStream(t, 40*time.Second, 6*time.Second, 9*time.Minute+27*time.Second,
		2, 3669, errors.New("unexpected EOF"))
	got := out.String()
	if !strings.Contains(got, "idle cap on the egress path") {
		t.Fatalf("want the idle diagnosis:\n%s", got)
	}
	if strings.Contains(got, "wall-clock cap") {
		t.Fatalf("minutes of silence is an idle kill, not a wall-clock cap:\n%s", got)
	}
}
