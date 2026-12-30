// Test-only OCI Distribution 1.1 registry. BuildKit RUN and macOS each
// bind their own loopback. Only the local exporter connects the two stores.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"sync/atomic"
	"time"

	"github.com/google/go-containerregistry/pkg/registry"
)

const prefix = "/v2/test/image/manifests/"

func main() {
	guest := len(os.Args) == 1
	dir, address := "/store", "127.0.0.1:5019"
	if !guest {
		dir, address = os.Args[1], "127.0.0.1:0"
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		log.Fatal(err)
	}

	store := registry.New(registry.WithBlobHandler(registry.NewDiskBlobHandler(dir)))
	tags := []string{"arm64", "amd64", "bake", "compose", "compose-extra", "attested"}
	if !guest {
		for _, tag := range tags {
			if tag == "attested" {
				continue // The host fixture only re-registers ordinary image manifests.
			}
			data, err := os.ReadFile(dir + "/" + tag)
			if err != nil {
				log.Fatal(err)
			}
			req := httptest.NewRequest("PUT", prefix+tag, bytes.NewReader(data))
			req.Header.Set("Content-Type", "application/vnd.oci.image.manifest.v1+json")
			resp := httptest.NewRecorder()
			store.ServeHTTP(resp, req)
			if resp.Code != 201 {
				log.Fatal(resp.Body)
			}
		}
	}
	complete := make(chan string, len(tags))
	var cachePath atomic.Value
	var cacheRead atomic.Bool
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		user, pass, ok := r.BasicAuth()
		if !ok || user != "fixture" || pass != "temporary" {
			w.Header().Set("WWW-Authenticate", "Basic realm=\"fixture\"")
			http.Error(w, "auth required", 401)
			return
		}
		if guest && r.Method == "PUT" {
			for _, tag := range tags {
				if r.URL.Path != prefix+tag {
					continue
				}
				data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
				if err != nil {
					log.Fatal(err)
				}
				if err = os.WriteFile(dir+"/"+tag, data, 0600); err != nil {
					log.Fatal(err)
				}
				r.Body = io.NopCloser(bytes.NewReader(data))
				defer func() { complete <- tag }()
			}
		}
		if guest && r.Method == "PUT" && r.URL.Path == prefix+"cache" {
			data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
			if err != nil {
				log.Fatal(err)
			}
			cachePath.Store(fmt.Sprintf("%ssha256:%x", prefix, sha256.Sum256(data)))
			r.Body = io.NopCloser(bytes.NewReader(data))
		}
		if guest && r.Method == "GET" && (r.URL.Path == cachePath.Load() || r.URL.Path == prefix+"cache") {
			cacheRead.Store(true)
		}
		store.ServeHTTP(w, r)
	})
	listener, err := net.Listen("tcp", address)
	if err != nil {
		log.Fatal(err)
	}
	server := http.Server{Handler: handler, ReadHeaderTimeout: 5 * time.Second}
	fmt.Println(listener.Addr())
	go func() {
		if err := server.Serve(listener); err != http.ErrServerClosed {
			log.Fatal(err)
		}
	}()
	deadline := time.After(240 * time.Second)
	seen := map[string]bool{}
	for len(seen) < len(tags) {
		select {
		case tag := <-complete:
			seen[tag] = true
		case <-deadline:
			log.Fatal("registry timed out")
		}
	}
	if !cacheRead.Load() {
		log.Fatal("cache manifest never requested")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := server.Shutdown(ctx); err != nil {
		log.Fatal(err)
	}
}
