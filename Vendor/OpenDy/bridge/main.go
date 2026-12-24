// DouDuo's iOS adapter. The Swift caller serializes operations on a worker queue.
package main

import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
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

// handset is a mainland Galaxy Z Fold8 (inner screen). It only applies to newly registered
// profiles, so changing it needs a new profile path on the Swift side.
var handset = model.Device{
	Brand:      "samsung",
	Model:      "SM-F9710",
	OSVersion:  "17",
	OSAPI:      37,
	Build:      "CP2A.260605.016",
	Resolution: "1848*2448",
	DPI:        420,
}

// open installs the login for one call. The caller must clear it afterwards.
func (s *source) open(path, cookies string) error {
	if s.client == nil {
		httpClient := &http.Client{Transport: trace, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		c, err := adapters.NewClient(path, sdk.Options{Transport: httptransport.NewWithClient(httpClient), Device: handset})
		if err != nil {
			return err
		}
		s.client = c
	}
	// No session store. Keep only anonymous device metadata and feed pagination between calls.
	return s.client.SetSession(sdk.SessionFromCookies(sdk.ParseCookieHeader(cookies), ""))
}

// account reports who the App API takes the login for: "account:<uid>", "login" when it does not
// recognize one, or a status code.
func (s *source) account(ctx context.Context, path, cookies string) string {
	if err := s.open(path, cookies); err != nil {
		return "error"
	}
	defer s.client.ClearSession()
	p, err := s.client.CheckSession(ctx)
	var api *sdk.APIError
	switch {
	case err == nil:
		return "account:" + p.UID
	case errors.Is(err, sdk.ErrNeedLogin):
		return "login"
	case errors.As(err, &api):
		return "status:" + strconv.Itoa(int(api.StatusCode))
	}
	return "error"
}

func (s *source) request(ctx context.Context, path, generation, cookies, action, id string) ([]model.Aweme, error) {
	if err := s.open(path, cookies); err != nil {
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
	if C.GoString(action) == "account" {
		return C.CString(app.account(ctx, C.GoString(path), C.GoString(cookies)))
	}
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
