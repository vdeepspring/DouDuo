// DouDuo's iOS adapter. The Swift caller serializes operations on a worker queue.
package main

import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"github.com/margbug01/opendy/adapters"
	"github.com/margbug01/opendy/adapters/httptransport"
	"github.com/margbug01/opendy/sdk"
	"github.com/margbug01/opendy/sdk/model"
)

// source follows MyDouyin's internal/dy/appfeed.go: one client that keeps a login for as long as it
// is the one in use, on the SDK's default handset.
type source struct {
	client     *sdk.Client // the recommendations, with the login
	guest      *sdk.Client // related videos and details: MyDouyin never sends a login there
	feed       *sdk.FeedSession
	login      string // the login feed belongs to
	generation string
}

var app source

// emptyPages is how many pages in a row may bring nothing before the caller turns to the web feed.
const emptyPages = 8

func (s *source) open(path string) error {
	if s.client != nil {
		return nil
	}
	options := sdk.Options{Transport: httptransport.NewWithClient(&http.Client{Timeout: 60 * time.Second, Transport: trace}), RetryAttempts: 2}
	client, err := adapters.NewClient(path, options)
	if err != nil {
		return err
	}
	guest, err := adapters.NewClient(path, options)
	if err != nil {
		return err
	}
	s.client, s.guest = client, guest
	return nil
}

// session is the feed of the login cookies hold. Another login or generation starts its own.
func (s *source) session(generation, cookies string) (*sdk.FeedSession, error) {
	m := sdk.ParseCookieHeader(cookies)
	login := m["sessionid"] + "|" + m["sid_tt"]
	if s.feed == nil || login != s.login || generation != s.generation {
		// No session store, so the login stays in memory.
		if err := s.client.SetSession(sdk.SessionFromCookies(m, "")); err != nil {
			return nil, err
		}
		s.feed, s.login, s.generation = s.client.NewFeedSession(), login, generation
	}
	return s.feed, nil
}

func (s *source) request(ctx context.Context, path, generation, cookies, action, id string) ([]model.Aweme, error) {
	if err := s.open(path); err != nil {
		return nil, err
	}
	switch action {
	case "detail":
		item, err := s.guest.VideoDetail(ctx, id)
		if err != nil {
			return nil, err
		}
		if item == nil || item.ID != id {
			return nil, sdk.ErrNotFound
		}
		return []model.Aweme{*item}, nil
	case "related":
		page, err := s.guest.RelatedFeed(ctx, id, 10, 0)
		if err != nil {
			return nil, err
		}
		return page.Items, nil
	case "next", "refresh":
		feed, err := s.session(generation, cookies)
		if err != nil {
			return nil, err
		}
		next := feed.Next
		if action == "refresh" && feed.Snapshot().Started {
			next = feed.Refresh
		}
		for range emptyPages {
			page, err := next(ctx)
			if err != nil {
				return nil, err
			}
			if len(page.Items) > 0 {
				return page.Items, nil
			}
			next = feed.Next
		}
		return nil, nil
	}
	return nil, sdk.ErrInvalidOptions
}

// Return only content or a fixed error category, never transport diagnostics or credentials.
//
//export DDOpenDyRequest
func DDOpenDyRequest(path, generation, cookies, action, id *C.char) (result *C.char) {
	defer func() {
		if recover() != nil {
			app = source{}
			result = C.CString("error")
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	items, err := app.request(ctx, C.GoString(path), C.GoString(generation), C.GoString(cookies), C.GoString(action), C.GoString(id))
	if errors.Is(err, sdk.ErrRateLimited) || errors.Is(err, sdk.ErrVerifyRequired) || errors.Is(err, sdk.ErrNeedLogin) {
		return C.CString("restricted")
	}
	if err != nil {
		return C.CString("error")
	}
	if len(items) == 0 {
		return C.CString("[]")
	}
	data, err := json.Marshal(items)
	if err != nil {
		return C.CString("error")
	}
	return C.CString(string(data))
}

func main() {}
