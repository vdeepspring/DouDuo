package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestTrace(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Add("Set-Cookie", "sessionid=renewed; Path=/; HttpOnly")
		w.Header().Add("Set-Cookie", "sid_tt=; Path=/; Max-Age=0")
		w.Header().Add("Set-Cookie", "uid_tt=old; Expires=Thu, 01 Jan 1970 00:00:00 GMT")
		w.Header().Add("Set-Cookie", "ttreq=guest")
	}))
	defer srv.Close()
	r := &recorder{next: http.DefaultTransport}
	req, _ := http.NewRequest("GET", srv.URL+"/aweme/v2/feed/?device_id=1", nil)
	req.Header.Set("Cookie", "sessionid=old; ttreq=guest")
	resp, err := (&http.Client{Transport: r}).Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	hops := r.take()
	if len(hops) != 1 || hops[0].Status != 200 || len(hops[0].Set) != 4 {
		t.Fatalf("hop = %+v", hops)
	}
	want := []setCookie{{"sessionid", "renewed"}, {"sid_tt", ""}, {"uid_tt", ""}, {"ttreq", "guest"}}
	for i, c := range want {
		if hops[0].Set[i] != c {
			t.Fatalf("cookie %d = %+v, want %+v", i, hops[0].Set[i], c)
		}
	}
	if r.take() != nil {
		t.Fatal("trace kept after reading")
	}
}
