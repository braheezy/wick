// Mirror docker/compose v5.8.1 cmd/main.go before plugin execution.
package main

import (
	"log"

	"github.com/docker/cli/cli/command"
	commands "github.com/docker/compose/v5/cmd/compose"
)

func main() {
	client, err := command.NewDockerCli()
	if err != nil {
		log.Fatal(err)
	}
	root := commands.RootCommand(client, &commands.BackendOptions{})
	root.AddCommand(commands.HooksCommand())
	if err := snapshot(root, "docker "); err != nil {
		log.Fatal(err)
	}
}
