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

type source struct {
	client     *sdk.Client
	feed       *sdk.FeedSession
	generation string
}

var app source

func (s *source) request(ctx context.Context, path, generation, cookies, action, id string) ([]model.Aweme, error) {
	if s.client == nil {
		httpClient := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		c, err := adapters.NewClient(path, sdk.Options{Transport: httptransport.NewWithClient(httpClient)})
		if err != nil {
			return nil, err
		}
		s.client = c
	}
	// No session store. Keep only anonymous device metadata and feed pagination between calls.
	if err := s.client.SetSession(sdk.SessionFromCookies(sdk.ParseCookieHeader(cookies), "")); err != nil {
		return nil, err
	}
	defer s.client.ClearSession()
	if s.feed == nil || s.generation != generation {
		s.feed, s.generation = s.client.NewFeedSession(), generation
	}
	var page *model.FeedPage
	var err error
	switch action {
	case "detail":
		item, err := s.client.VideoDetail(ctx, id)
		if err != nil {
			return nil, err
		}
		if item == nil || item.ID != id {
			return nil, sdk.ErrNotFound
		}
		return []model.Aweme{*item}, nil
	case "related":
		page, err = s.client.RelatedFeed(ctx, id, 10, 0)
	case "next", "refresh":
		if action == "refresh" && s.feed.Snapshot().Started {
			page, err = s.feed.Refresh(ctx)
		} else {
			page, err = s.feed.Next(ctx)
		}
	default:
		return nil, sdk.ErrInvalidOptions
	}
	if err != nil {
		return nil, err
	}
	return page.Items, nil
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
