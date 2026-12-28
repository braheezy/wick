// docker/buildx cmd/buildx/main.go registers this root in plugin mode.
package main

import (
	"log"

	"github.com/docker/buildx/commands"
	"github.com/docker/cli/cli/command"
)

func main() {
	client, err := command.NewDockerCli()
	if err != nil {
		log.Fatal(err)
	}
	if err := snapshot(commands.NewRootCmd("buildx", true, client), "docker "); err != nil {
		log.Fatal(err)
	}
}
