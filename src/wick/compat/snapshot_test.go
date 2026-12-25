// Run inside docker/cli v29.10.2 cmd/docker. See agents/CLI.md.
package main

import (
	"testing"

	"github.com/docker/cli/cli/command"
)

func TestWickSnapshot(t *testing.T) {
	client, err := command.NewDockerCli()
	if err != nil {
		t.Fatal(err)
	}
	top := newDockerCommand(client)
	top.SetArgs([]string{})
	root, _, err := top.HandleGlobalFlags()
	if err != nil {
		t.Fatal(err)
	}
	if err := snapshot(root, ""); err != nil {
		t.Fatal(err)
	}
}
