// Disposable BuildKit loopback fixture. Git protocol v0, gitprotocol-pack
// and gitprotocol-http. Git handles negotiation and pack generation.
package main

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"time"
)

func git(args ...string) {
	c := exec.Command("/usr/bin/git", args...)
	c.Stdout = os.Stdout
	c.Stderr = os.Stderr
	if err := c.Run(); err != nil {
		panic(err)
	}
}

func serve(conn net.Conn) {
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(time.Second * 25))
	var h [4]byte
	if _, err := io.ReadFull(conn, h[:]); err != nil {
		return
	}
	n, err := strconv.ParseUint(string(h[:]), 16, 16)
	if err != nil || n < 4 {
		return
	}
	if _, err := io.CopyN(io.Discard, conn, int64(n)-4); err != nil {
		return
	}
	cmd := exec.Command("/usr/bin/git", "upload-pack", "/src")
	f, err := conn.(*net.TCPConn).File()
	if err != nil {
		panic(err)
	}
	defer f.Close()
	cmd.Stdin = f
	cmd.Stdout = f
	cmd.Stderr = os.Stderr
	if err = cmd.Run(); err != nil {
		fmt.Println(err)
	}
}

func upload(w http.ResponseWriter, r *http.Request) {
	args := []string{"upload-pack", "--stateless-rpc"}
	switch r.Method + " " + r.URL.Path {
	case "GET /src.git/info/refs":
		w.Header().Set("Content-Type", "application/x-git-upload-pack-advertisement")
		fmt.Fprint(w, "001e# service=git-upload-pack\n0000")
		args = append(args, "--advertise-refs")
	case "POST /src.git/git-upload-pack":
		w.Header().Set("Content-Type", "application/x-git-upload-pack-result")
	default:
		http.NotFound(w, r)
		return
	}
	cmd := exec.Command("/usr/bin/git", append(args, "/web")...)
	cmd.Stdin = http.MaxBytesReader(w, r.Body, 65536)
	cmd.Stdout = w
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		panic(err)
	}
}

func repository(path string) {
	if err := os.Mkdir(path, 0755); err != nil {
		panic(err)
	}
	if err := os.Chdir(path); err != nil {
		panic(err)
	}
	git("init", "-b", "main", "--template=")
	if err := os.WriteFile("Dockerfile", []byte("FROM scratch\nCOPY marker /marker\n"), 0644); err != nil {
		panic(err)
	}
	if err := os.WriteFile("marker", []byte(path), 0644); err != nil {
		panic(err)
	}
	git("add", "Dockerfile", "marker")
	git("-c", "user.name=Test", "-c", "user.email=example@example.invalid", "commit", "-m", "init")
}

func main() {
	os.Mkdir("/tmp", 0777)
	// Different commits force all transports to transfer a pack.
	repository("/src")
	repository("/web")
	repository("/private.git")
	repository("/release.git")
	secure := listenSSH()
	defer secure.Close()
	l, err := net.Listen("tcp", "127.0.0.1:19418")
	if err != nil {
		panic(err)
	}
	defer l.Close()
	l.(*net.TCPListener).SetDeadline(time.Now().Add(45 * time.Second))
	web, err := net.Listen("tcp", "127.0.0.1:19419")
	if err != nil {
		panic(err)
	}
	defer web.Close()
	server := http.Server{Handler: http.HandlerFunc(upload), ReadTimeout: 10 * time.Second, WriteTimeout: 10 * time.Second}
	go server.Serve(web)
	fmt.Println("test git ready")
	for {
		conn, err := l.Accept()
		if err != nil {
			return
		}
		go serve(conn)
	}
}
