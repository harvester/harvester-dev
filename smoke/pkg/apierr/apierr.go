// Package apierr classifies errors returned by Kubernetes API clients.
package apierr

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"syscall"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	utilnet "k8s.io/apimachinery/pkg/util/net"
	"k8s.io/apimachinery/pkg/util/wait"
)

// IsTransient reports whether err is a temporary API error that a poll
// should retry rather than fail on. Examples are a dropped or refused
// connection to the API endpoint (for instance while the VIP moves to
// another node), a request timeout, or a server error status such as 503
// or 429.
//
// A canceled context is not transient: the caller gave up. Any other API
// status, such as NotFound, Forbidden or Invalid, is not transient either;
// callers handle NotFound themselves.
func IsTransient(err error) bool {
	if err == nil || errors.Is(err, context.Canceled) {
		return false
	}

	var status apierrors.APIStatus
	if errors.As(err, &status) {
		switch status.Status().Code {
		case http.StatusInternalServerError,
			http.StatusBadGateway,
			http.StatusServiceUnavailable,
			http.StatusGatewayTimeout,
			http.StatusTooManyRequests:
			return true
		}
		return apierrors.IsServerTimeout(err) || apierrors.IsTimeout(err)
	}

	return errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, syscall.ENETUNREACH) ||
		utilnet.IsHTTP2ConnectionLost(err) ||
		utilnet.IsConnectionReset(err) ||
		utilnet.IsConnectionRefused(err) ||
		utilnet.IsProbableEOF(err) ||
		utilnet.IsTimeout(err)
}

// Logf is the signature of testing.T.Logf.
type Logf func(format string, args ...any)

// Poll lets the condition of a poll, such as one passed to wait.For, retry
// after a transient API error instead of ending the poll. It keeps the
// transient error of the latest attempt so a timeout can report it.
//
// Call Reset at the start of each attempt, pass API errors to Check, and
// pass the error of the finished poll to Wrap. Pass only errors of API
// calls to Check: other errors may contain text that looks transient.
type Poll struct {
	logf Logf
	last error
}

// NewPoll returns a Poll that logs retried errors with logf.
func NewPoll(logf Logf) *Poll {
	return &Poll{logf: logf}
}

// Reset forgets the transient error of the previous attempt.
func (p *Poll) Reset() {
	p.last = nil
}

// Check returns a nil error for a transient err so the poll continues,
// and err itself otherwise so the poll stops.
func (p *Poll) Check(err error) (bool, error) {
	if IsTransient(err) {
		p.last = err
		p.logf("Retrying after transient API error: %v", err)
		return false, nil
	}
	return false, err
}

// Wrap adds the transient error of the latest attempt, if any, to err, the
// error of the finished poll.
func (p *Poll) Wrap(err error) error {
	if err == nil || p.last == nil {
		return err
	}
	return fmt.Errorf("%w (last poll: %v)", err, p.last)
}

// Retry calls fn every interval until it returns nil or an error that is
// not transient, or until timeout passes. Use it for a single API read
// that must not fail on a dropped connection. Do not use it for writes:
// a write whose response was lost may have been applied.
func Retry(ctx context.Context, logf Logf, interval, timeout time.Duration, fn func(context.Context) error) error {
	poll := NewPoll(logf)
	err := wait.PollUntilContextTimeout(ctx, interval, timeout, true, func(ctx context.Context) (bool, error) {
		poll.Reset()
		if err := fn(ctx); err != nil {
			return poll.Check(err)
		}
		return true, nil
	})
	return poll.Wrap(err)
}
