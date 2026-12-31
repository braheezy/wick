// A single-use guest loopback Git server. Only the disposable client
// identity and the fixture's fixed upload-pack command are accepted.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"time"

	"golang.org/x/crypto/ssh"
)

func listenSSH() net.Listener {
	raw, err := os.ReadFile("/client.pub")
	if err != nil {
		panic(err)
	}
	client, _, _, _, err := ssh.ParseAuthorizedKey(raw)
	if err != nil {
		panic(err)
	}
	cfg := &ssh.ServerConfig{PublicKeyCallback: func(c ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
		if c.User() == "git" && bytes.Equal(k.Marshal(), client.Marshal()) {
			return nil, nil
		}
		return nil, errors.New("unexpected client")
	}}
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		panic(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		panic(err)
	}
	cfg.AddHostKey(signer)
	l, err := net.Listen("tcp", "127.0.0.1:22")
	if err != nil {
		panic(err)
	}
	go func() {
		for i := 0; i < 24; i++ {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go serveSSH(c, cfg)
		}
	}()
	return l
}

func serveSSH(c net.Conn, cfg *ssh.ServerConfig) {
	defer c.Close()
	c.SetDeadline(time.Now().Add(20 * time.Second))
	conn, channels, reqs, err := ssh.NewServerConn(c, cfg)
	if err != nil {
		return
	} // BuildKit also opens a connection for host-key discovery.
	defer conn.Close()
	go ssh.DiscardRequests(reqs)
	ch, ok := <-channels
	if !ok || ch.ChannelType() != "session" {
		return
	}
	session, requests, err := ch.Accept()
	if err != nil {
		return
	}
	defer session.Close()
	for req := range requests {
		var payload struct{ Command string }
		if req.Type != "exec" || ssh.Unmarshal(req.Payload, &payload) != nil {
			req.Reply(false, nil)
			continue
		}
		var repo string
		switch payload.Command {
		case "git-upload-pack '/private.git'":
			repo = "/private.git"
		case "git-upload-pack '/release.git'":
			repo = "/release.git"
		default:
			req.Reply(false, nil)
			continue
		}
		req.Reply(true, nil)
		cmd := exec.Command("/usr/bin/git", "upload-pack", repo)
		input, err := cmd.StdinPipe()
		if err != nil {
			return
		}
		go func() { defer input.Close(); io.Copy(input, session) }()
		cmd.Stdout = session
		cmd.Stderr = session.Stderr()
		status := uint32(0)
		if cmd.Run() != nil {
			status = 1
		}
		session.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{status}))
		return
	}
}
