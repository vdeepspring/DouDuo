package main

import (
	"context"
	"errors"
	"net/url"
	"strings"
	"testing"

	"github.com/margbug01/opendy/adapters/memstore"
	"github.com/margbug01/opendy/sdk"
	"github.com/margbug01/opendy/sdk/model"
)

type fixtureTransport struct {
	calls []*sdk.Request
}

func (f *fixtureTransport) Do(_ context.Context, r *sdk.Request) (*sdk.Response, error) {
	f.calls = append(f.calls, r)
	u, _ := url.Parse(r.URL)
	var body []byte
	switch u.Path {
	case "/aweme/v2/feed/":
		// max_cursor=17, has_more=0, one post with ID "123".
		body = []byte{24, 17, 32, 0, 42, 5, 10, 3, '1', '2', '3'}
	case "/aweme/v1/aweme/detail/":
		body = []byte(`{"status_code":0,"aweme_detail":{"aweme_id":"123","desc":"detail"}}`)
	case "/aweme/v1/related/feed/":
		body = []byte(`{"status_code":0,"aweme_list":[{"aweme_id":"456"}]}`)
	default:
		return nil, errors.New("unexpected request")
	}
	return &sdk.Response{StatusCode: 200, Body: body}, nil
}

func newSource(t *testing.T) (*source, *fixtureTransport) {
	t.Helper()
	store := memstore.New()
	if err := store.Save(t.Context(), &model.Profile{DeviceID: "1", InstallID: "2"}); err != nil {
		t.Fatal(err)
	}
	transport := new(fixtureTransport)
	client := func() *sdk.Client {
		c, err := sdk.NewClient(sdk.Options{Transport: transport, ProfileStore: store})
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	return &source{client: client(), guest: client()}, transport
}

func TestFeed(t *testing.T) {
	s, transport := newSource(t)
	const own = "sessionid=fixture; unrelated=value"
	for i, c := range []struct {
		action, generation, cookies, pull, cursor string
		count, calls                              int
	}{
		{"next", "a", own, "0", "0", 1, 1},
		{"next", "a", own, "2", "17", 0, emptyPages}, // the same post again: nothing new, so it reads on
		{"refresh", "a", own, "1", "0", 0, emptyPages},
		{"next", "b", own, "0", "0", 1, 1},               // another generation starts over
		{"next", "b", "sessionid=other", "0", "0", 1, 1}, // so does another login
		{"next", "b", "", "0", "0", 1, 1},                // and none at all
	} {
		transport.calls = nil
		items, err := s.request(t.Context(), "", c.generation, c.cookies, c.action, "")
		if err != nil || len(items) != c.count || len(transport.calls) != c.calls {
			t.Fatalf("step %d: items=%d calls=%d err=%v", i, len(items), len(transport.calls), err)
		}
		r := transport.calls[0]
		u, _ := url.Parse(r.URL)
		if u.Query().Get("pull_type") != c.pull || u.Query().Get("max_cursor") != c.cursor {
			t.Fatalf("wrong pagination at %d", i)
		}
		if u.Query().Get("device_type") != model.DefaultDevice.Model {
			t.Fatalf("wrong handset: %s", r.Headers["User-Agent"])
		}
		session, _, _ := strings.Cut(c.cookies, ";")
		if sent := r.Headers["Cookie"]; strings.Contains(sent, "sessionid=") != (session != "") ||
			!strings.Contains(sent, session) || strings.Contains(sent, "unrelated") {
			t.Fatalf("wrong cookie scope at %d", i)
		}
	}
}

func TestGuest(t *testing.T) {
	s, transport := newSource(t)
	read := func(action, id string) ([]model.Aweme, error) {
		return s.request(t.Context(), "", "a", "sessionid=fixture", action, id)
	}
	if _, err := read("next", ""); err != nil {
		t.Fatal(err)
	}
	transport.calls = nil
	if _, err := read("detail", "999"); !errors.Is(err, sdk.ErrNotFound) {
		t.Fatal("detail id mismatch")
	}
	if items, err := read("detail", "123"); err != nil || len(items) != 1 || items[0].Desc != "detail" {
		t.Fatal("detail", err)
	}
	if items, err := read("related", "123"); err != nil || len(items) != 1 || items[0].ID != "456" {
		t.Fatal("related", err)
	}
	for _, r := range transport.calls {
		if strings.Contains(r.Headers["Cookie"], "sessionid") {
			t.Fatal("login sent outside the recommendations")
		}
	}
	if _, err := read("account", ""); !errors.Is(err, sdk.ErrInvalidOptions) {
		t.Fatal("unknown action")
	}
}

type rotatingTransport struct {
	fixtureTransport
	replyCookies []map[string]string
}

func (rt *rotatingTransport) Do(ctx context.Context, r *sdk.Request) (*sdk.Response, error) {
	resp, err := rt.fixtureTransport.Do(ctx, r)
	if err != nil {
		return nil, err
	}
	idx := len(rt.calls) - 1
	if idx < len(rt.replyCookies) {
		resp.Cookies = rt.replyCookies[idx]
	}
	return resp, nil
}

func TestRenewedSessionCookie(t *testing.T) {
	store := memstore.New()
	if err := store.Save(t.Context(), &model.Profile{DeviceID: "1", InstallID: "2"}); err != nil {
		t.Fatal(err)
	}
	rt := &rotatingTransport{
		replyCookies: []map[string]string{
			{"sessionid": "rotated", "sid_tt": ""},
		},
	}
	c, err := sdk.NewClient(sdk.Options{Transport: rt, ProfileStore: store})
	if err != nil {
		t.Fatal(err)
	}
	s := &source{client: c, guest: c}
	if _, err := s.request(t.Context(), "", "a", "sessionid=initial; sid_tt=keep", "next", ""); err != nil {
		t.Fatal(err)
	}
	// Second call triggers empty-page loop inside the same session; it must carry the rotated sessionid
	// and keep sid_tt intact (not overwritten with empty string).
	if _, err := s.request(t.Context(), "", "a", "sessionid=initial; sid_tt=keep", "next", ""); err != nil {
		t.Fatal(err)
	}
	if len(rt.calls) < 2 {
		t.Fatalf("expected at least 2 calls, got %d", len(rt.calls))
	}
	got := rt.calls[1].Headers["Cookie"]
	if !strings.Contains(got, "sessionid=rotated") || !strings.Contains(got, "sid_tt=keep") {
		t.Fatalf("expected rotated sessionid and preserved sid_tt, got %q", got)
	}
}
