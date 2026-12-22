package apierr

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// These tests build errors locally; they contact no cluster.

// urlErr wraps err the way the HTTP client does for a failed request.
func urlErr(err error) error {
	return &url.Error{Op: "Get", URL: "https://10.100.2.100:6443/apis/apps/v1/namespaces/kube-system/deployments/x", Err: err}
}

// opErr wraps a syscall error the way the net package does.
func opErr(errno syscall.Errno) error {
	return &net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", errno)}
}

type timeoutErr struct{}

func (timeoutErr) Error() string   { return "i/o timeout" }
func (timeoutErr) Timeout() bool   { return true }
func (timeoutErr) Temporary() bool { return true }

func TestIsTransient(t *testing.T) {
	gr := schema.GroupResource{Group: "apps", Resource: "deployments"}

	tests := []struct {
		name string
		err  error
		want bool
	}{
		{"nil", nil, false},

		// Seen in https://github.com/harvester/harvester/actions/runs/50881462784
		// after the VIP moved to another node.
		{"http2 connection lost", urlErr(errors.New("http2: client connection lost")), true},
		{"http2 GOAWAY", urlErr(errors.New("http2: server sent GOAWAY and closed the connection; LastStreamID=1")), true},
		{"connection refused", urlErr(opErr(syscall.ECONNREFUSED)), true},
		{"connection reset", urlErr(opErr(syscall.ECONNRESET)), true},
		{"host unreachable", urlErr(opErr(syscall.EHOSTUNREACH)), true},
		{"network unreachable", urlErr(opErr(syscall.ENETUNREACH)), true},
		{"EOF", urlErr(io.EOF), true},
		{"unexpected EOF", urlErr(io.ErrUnexpectedEOF), true},
		{"network timeout", urlErr(timeoutErr{}), true},
		{"request deadline", urlErr(context.DeadlineExceeded), true},
		{"wrapped by caller", fmt.Errorf("failed to get deployment kube-system/x: %w", urlErr(errors.New("http2: client connection lost"))), true},

		{"server timeout", apierrors.NewServerTimeout(gr, "get", 1), true},
		{"gateway timeout", apierrors.NewTimeoutError("request timed out", 1), true},
		{"too many requests", apierrors.NewTooManyRequests("slow down", 1), true},
		{"service unavailable", apierrors.NewServiceUnavailable("apiserver is shutting down"), true},
		{"internal error", apierrors.NewInternalError(errors.New("etcdserver: leader changed")), true},
		{"bad gateway", apierrors.NewGenericServerResponse(502, "get", gr, "x", "", 0, false), true},

		{"canceled", urlErr(context.Canceled), false},
		{"not found", apierrors.NewNotFound(gr, "x"), false},
		{"forbidden", apierrors.NewForbidden(gr, "x", errors.New("no access")), false},
		{"unauthorized", apierrors.NewUnauthorized("bad token"), false},
		{"invalid", apierrors.NewBadRequest("bad request"), false},
		{"other error", errors.New("no kind is registered for the type"), false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := IsTransient(tt.err); got != tt.want {
				t.Errorf("IsTransient(%v) = %v, want %v", tt.err, got, tt.want)
			}
		})
	}
}

var errConnLost = urlErr(errors.New("http2: client connection lost"))

func TestPoll(t *testing.T) {
	poll := NewPoll(t.Logf)

	if done, err := poll.Check(errConnLost); done || err != nil {
		t.Fatalf("Check(transient) = %v, %v; want false, nil", done, err)
	}
	wrapped := poll.Wrap(context.DeadlineExceeded)
	if !errors.Is(wrapped, context.DeadlineExceeded) || !strings.Contains(wrapped.Error(), "client connection lost") {
		t.Errorf("Wrap after a transient error = %v; want the poll error and the transient error", wrapped)
	}

	notFound := apierrors.NewNotFound(schema.GroupResource{Resource: "nodes"}, "x")
	poll.Reset()
	if done, err := poll.Check(notFound); done || err != notFound {
		t.Fatalf("Check(not found) = %v, %v; want false, %v", done, err, notFound)
	}
	if err := poll.Wrap(notFound); err != notFound {
		t.Errorf("Wrap after Reset = %v; want %v unchanged", err, notFound)
	}
	if err := poll.Wrap(nil); err != nil {
		t.Errorf("Wrap(nil) = %v; want nil", err)
	}
}

func TestRetry(t *testing.T) {
	ctx := context.Background()
	notFound := apierrors.NewNotFound(schema.GroupResource{Resource: "nodes"}, "x")

	t.Run("succeeds after transient errors", func(t *testing.T) {
		calls := 0
		err := Retry(ctx, t.Logf, time.Millisecond, time.Second, func(context.Context) error {
			calls++
			if calls < 3 {
				return errConnLost
			}
			return nil
		})
		if err != nil || calls != 3 {
			t.Errorf("Retry = %v after %d calls; want nil after 3", err, calls)
		}
	})

	t.Run("stops on other errors", func(t *testing.T) {
		calls := 0
		err := Retry(ctx, t.Logf, time.Millisecond, time.Second, func(context.Context) error {
			calls++
			return notFound
		})
		if !apierrors.IsNotFound(err) || calls != 1 {
			t.Errorf("Retry = %v after %d calls; want NotFound after 1", err, calls)
		}
	})

	t.Run("reports the transient error on timeout", func(t *testing.T) {
		err := Retry(ctx, t.Logf, time.Millisecond, 20*time.Millisecond, func(context.Context) error {
			return errConnLost
		})
		if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), "client connection lost") {
			t.Errorf("Retry = %v; want a deadline error naming the transient error", err)
		}
	})
}
