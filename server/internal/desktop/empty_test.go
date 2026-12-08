package desktop

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/rs/zerolog"
)

type fakeRoom struct {
	empty atomic.Bool

	mu      sync.Mutex
	actions []string
	fail    error
	calls   chan string
}

func newFakeRoom(empty bool) *fakeRoom {
	r := &fakeRoom{calls: make(chan string, 16)}
	r.empty.Store(empty)
	return r
}

func (r *fakeRoom) run(ctx context.Context, action string) error {
	r.mu.Lock()
	r.actions = append(r.actions, action)
	err := r.fail
	r.mu.Unlock()
	r.calls <- action
	return err
}

func (r *fakeRoom) expect(t *testing.T, action string) {
	t.Helper()
	select {
	case got := <-r.calls:
		if got != action {
			t.Fatalf("supervisorctl %s, want %s", got, action)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("supervisorctl %s was not called", action)
	}
}

func (r *fakeRoom) expectNone(t *testing.T, wait time.Duration) {
	t.Helper()
	select {
	case got := <-r.calls:
		t.Fatalf("unexpected supervisorctl %s", got)
	case <-time.After(wait):
	}
}

func startEmptyProgram(t *testing.T, r *fakeRoom, timeout time.Duration) *emptyProgram {
	t.Helper()
	p := newEmptyProgram(zerolog.Nop(), timeout, r.empty.Load, r.run)
	shutdown := make(chan struct{})
	done := make(chan struct{})
	go func() {
		p.work(shutdown)
		close(done)
	}()
	t.Cleanup(func() {
		close(shutdown)
		<-done
	})
	return p
}

func TestEmptyProgramStopsAfterTimeoutAndStartsOnConnect(t *testing.T) {
	r := newFakeRoom(true)
	p := startEmptyProgram(t, r, 50*time.Millisecond)

	// empty since start
	p.roomChanged()
	r.expect(t, "stop")

	// further disconnects while the room stays empty change nothing
	p.roomChanged()
	r.expectNone(t, 150*time.Millisecond)

	r.empty.Store(false)
	p.roomChanged()
	r.expect(t, "start")

	// more connections, the program is known to be running
	p.roomChanged()
	r.expectNone(t, 100*time.Millisecond)

	r.empty.Store(true)
	p.roomChanged()
	r.expect(t, "stop")
}

func TestEmptyProgramKeepsRunningWhenSomebodyComesBack(t *testing.T) {
	r := newFakeRoom(true)
	p := startEmptyProgram(t, r, 200*time.Millisecond)

	p.roomChanged()
	time.Sleep(100 * time.Millisecond)

	// reconnecting before the timeout cancels the countdown; the program's state is
	// unknown after a neko restart, so it is started once
	r.empty.Store(false)
	p.roomChanged()
	r.expect(t, "start")
	r.expectNone(t, 300*time.Millisecond)
}

func TestEmptyProgramCountdownRestartsAfterReconnect(t *testing.T) {
	r := newFakeRoom(false)
	p := startEmptyProgram(t, r, 200*time.Millisecond)

	p.roomChanged()
	r.expect(t, "start")

	r.empty.Store(true)
	p.roomChanged() // countdown from here
	time.Sleep(150 * time.Millisecond)
	r.empty.Store(false)
	p.roomChanged()
	r.empty.Store(true)
	p.roomChanged() // a new countdown from here, the first one must not fire

	r.expectNone(t, 150*time.Millisecond)
	r.expect(t, "stop")
}

func TestEmptyProgramRetriesAfterFailure(t *testing.T) {
	r := newFakeRoom(true)
	r.fail = errors.New("supervisor is down")
	p := startEmptyProgram(t, r, 20*time.Millisecond)

	p.roomChanged()
	r.expect(t, "stop")

	// the state is unknown after the failure, so connecting starts the program
	r.mu.Lock()
	r.fail = nil
	r.mu.Unlock()
	r.empty.Store(false)
	p.roomChanged()
	r.expect(t, "start")
}
