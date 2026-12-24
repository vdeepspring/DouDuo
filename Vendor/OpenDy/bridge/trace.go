package main

import "C"

import (
	"encoding/json"
	"net/http"
	"sync"
	"time"
)

// setCookie has no value when the response cleared the cookie.
type setCookie struct {
	Name  string `json:"name"`
	Value string `json:"value,omitempty"`
}

type hop struct {
	Status int         `json:"status"`
	Set    []setCookie `json:"set"`
}

// recorder keeps each response's status and cookies for the log, which never shows their values.
type recorder struct {
	next http.RoundTripper
	mu   sync.Mutex
	hops []hop
}

var trace = &recorder{next: transport()}

// transport is set up as MyDouyin's (internal/dy/client.go, NewAt).
func transport() http.RoundTripper {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.MaxIdleConns, t.MaxIdleConnsPerHost = 32, 16
	return t
}

func (r *recorder) RoundTrip(req *http.Request) (*http.Response, error) {
	start := time.Now()
	resp, err := r.next.RoundTrip(req)
	h := hop{Set: []setCookie{}}
	if err == nil {
		h.Status = resp.StatusCode
		for _, c := range resp.Cookies() {
			s := setCookie{Name: c.Name}
			if c.MaxAge >= 0 && (c.Expires.IsZero() || c.Expires.After(start)) {
				s.Value = c.Value
			}
			h.Set = append(h.Set, s)
		}
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.hops) < 16 {
		r.hops = append(r.hops, h)
	}
	return resp, err
}

func (r *recorder) take() []hop {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := r.hops
	r.hops = nil
	return out
}

// DDOpenDyTrace returns the responses seen since the last call as JSON and forgets them.
//
//export DDOpenDyTrace
func DDOpenDyTrace() *C.char {
	data, err := json.Marshal(trace.take())
	if err != nil {
		return C.CString("[]")
	}
	return C.CString(string(data))
}
