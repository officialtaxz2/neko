package desktop

import (
	"context"
	"fmt"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog"

	"github.com/m1k1o/neko/server/pkg/types"
)

// supervisord configuration of the neko images, its socket is writable by the neko group
const supervisorConfig = "/etc/neko/supervisord.conf"

// how long a single supervisorctl call may take, the browser gets stopwaitsecs to exit
const supervisorTimeout = 30 * time.Second

// emptyProgram stops a supervisord program, usually the browser, once the room has been
// empty for timeout and starts it again when somebody connects. Media that keeps playing
// in the browser would otherwise use CPU and bandwidth for nobody.
type emptyProgram struct {
	logger    zerolog.Logger
	timeout   time.Duration
	roomEmpty func() bool
	// run calls supervisorctl with action "start" or "stop" for the program
	run func(ctx context.Context, action string) error

	mu      sync.Mutex
	timer   *time.Timer
	stopped bool // the program should be stopped because the room is empty

	changed chan struct{}
}

func newEmptyProgram(logger zerolog.Logger, timeout time.Duration, roomEmpty func() bool, run func(ctx context.Context, action string) error) *emptyProgram {
	return &emptyProgram{
		logger:    logger,
		timeout:   timeout,
		roomEmpty: roomEmpty,
		run:       run,
		changed:   make(chan struct{}, 1),
	}
}

// roomChanged must be called on start and every time the room may have become empty or
// not empty. A countdown that is already running is kept, so that it measures the whole
// time since the room was last left.
func (p *emptyProgram) roomChanged() {
	p.mu.Lock()
	defer p.mu.Unlock()

	if !p.roomEmpty() {
		if p.timer != nil {
			p.timer.Stop()
			p.timer = nil
		}
		// also when the program was not stopped by this process: it may have been stopped
		// before neko restarted, and the worker skips a program it knows to be running
		p.stopped = false
		p.notify()
		return
	}

	if p.stopped || p.timer != nil {
		return
	}

	var timer *time.Timer
	timer = time.AfterFunc(p.timeout, func() {
		p.mu.Lock()
		defer p.mu.Unlock()

		// cancelled or replaced while waiting for the lock
		if p.timer != timer {
			return
		}
		p.timer = nil

		if !p.roomEmpty() {
			return
		}

		p.stopped = true
		p.notify()
	})
	p.timer = timer
}

// notify wakes the worker, must be called with mu
func (p *emptyProgram) notify() {
	select {
	case p.changed <- struct{}{}:
	default:
	}
}

// work runs supervisorctl outside of mu, so that a connecting session is never held up
// while the browser exits. The state the program reached is unknown at first and after
// a failed call, then the next change always calls supervisorctl.
func (p *emptyProgram) work(shutdown <-chan struct{}) {
	known, running := false, false

	for {
		select {
		case <-shutdown:
			p.mu.Lock()
			if p.timer != nil {
				p.timer.Stop()
				p.timer = nil
			}
			p.mu.Unlock()
			return
		case <-p.changed:
		}

		p.mu.Lock()
		want := !p.stopped
		p.mu.Unlock()

		if known && running == want {
			continue
		}

		action := "start"
		if !want {
			action = "stop"
		}

		ctx, cancel := context.WithTimeout(context.Background(), supervisorTimeout)
		err := p.run(ctx, action)
		cancel()

		if err != nil {
			known = false
			p.logger.Err(err).Str("action", action).Msg("unable to change program for the empty room")
			continue
		}

		known, running = true, want
		if want {
			p.logger.Info().Msg("somebody connected, started program")
		} else {
			p.logger.Info().Dur("empty_timeout", p.timeout).Msg("room is empty, stopped program")
		}
	}
}

// supervisorctl starts or stops program. Starting a running program and stopping a
// stopped one are not errors: the state is unknown after a restart of neko.
func supervisorctl(program string) func(ctx context.Context, action string) error {
	return func(ctx context.Context, action string) error {
		out, err := exec.CommandContext(ctx, "supervisorctl", "-c", supervisorConfig, action, program).CombinedOutput()
		if err == nil {
			return nil
		}

		msg := strings.TrimSpace(string(out))
		if (action == "start" && strings.Contains(msg, "already started")) ||
			(action == "stop" && strings.Contains(msg, "not running")) {
			return nil
		}

		return fmt.Errorf("supervisorctl %s %s: %w: %s", action, program, err, msg)
	}
}

// StopProgramWhenEmpty stops desktop.empty_program once the room has been empty for
// desktop.empty_timeout and starts it again when somebody connects. It does nothing
// when desktop.empty_timeout is 0.
func (manager *DesktopManagerCtx) StopProgramWhenEmpty(sessions types.SessionManager) {
	if manager.config.EmptyTimeout <= 0 {
		return
	}

	logger := manager.logger.With().Str("empty_program", manager.config.EmptyProgram).Logger()

	// connection stats are updated before the connected and disconnected events are emitted
	p := newEmptyProgram(logger, manager.config.EmptyTimeout, func() bool {
		stats := sessions.Stats()
		return stats.TotalUsers+stats.TotalAdmins == 0
	}, supervisorctl(manager.config.EmptyProgram))

	sessions.OnConnected(func(session types.Session) {
		p.roomChanged()
	})

	sessions.OnDisconnected(func(session types.Session) {
		p.roomChanged()
	})

	manager.wg.Go(func() {
		p.work(manager.shutdown)
	})

	// the countdown also runs when nobody connects after neko started
	p.roomChanged()
}
