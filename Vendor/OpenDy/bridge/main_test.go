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

func TestRead(t *testing.T) {
	store := memstore.New()
	if err := store.Save(t.Context(), &model.Profile{DeviceID: "1", InstallID: "2"}); err != nil {
		t.Fatal(err)
	}
	transport := new(fixtureTransport)
	client, err := sdk.NewClient(sdk.Options{Transport: transport, ProfileStore: store})
	if err != nil {
		t.Fatal(err)
	}
	s := source{client: client}
	read := func(action, generation, cookies, id string) ([]model.Aweme, error) {
		t.Helper()
		rows, err := s.request(t.Context(), "", generation, cookies, action, id)
		if !client.Session().Empty() {
			t.Fatal("login retained between calls")
		}
		return rows, err
	}
	for i, c := range []struct {
		action, generation, pull, cursor string
		count                            int
	}{
		{"next", "a", "0", "0", 1}, {"next", "a", "2", "17", 0},
		{"refresh", "a", "1", "0", 0}, {"next", "b", "0", "0", 1},
	} {
		cookies := ""
		if c.generation == "a" {
			cookies = "sessionid=fixture; unrelated=value"
		}
		items, err := read(c.action, c.generation, cookies, "")
		if err != nil || len(items) != c.count {
			t.Fatalf("step %d: items=%d err=%v", i, len(items), err)
		}
		r := transport.calls[i]
		u, _ := url.Parse(r.URL)
		if u.Query().Get("pull_type") != c.pull || u.Query().Get("max_cursor") != c.cursor {
			t.Fatalf("wrong pagination at %d", i)
		}
		if strings.Contains(r.Headers["Cookie"], "sessionid=fixture") != (cookies != "") || strings.Contains(r.Headers["Cookie"], "unrelated") {
			t.Fatal("wrong cookie scope")
		}
	}
	if _, err := read("detail", "b", "", "999"); !errors.Is(err, sdk.ErrNotFound) {
		t.Fatal("detail id mismatch")
	}
	if items, err := read("detail", "b", "", "123"); err != nil || len(items) != 1 || items[0].Desc != "detail" {
		t.Fatal("detail", err)
	}
	if items, err := read("related", "b", "", "123"); err != nil || len(items) != 1 || items[0].ID != "456" {
		t.Fatal("related", err)
	}
}
