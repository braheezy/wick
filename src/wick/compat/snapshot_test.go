// Run inside docker/cli v29.10.2 cmd/docker. See agents/CLI.md.
package main

import (
	"encoding/json"
	"os"
	"reflect"
	"testing"

	"github.com/docker/cli/cli/command"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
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
	rows := map[string]any{}
	var visit func(*cobra.Command)
	visit = func(c *cobra.Command) {
		flags := map[string]any{}
		c.LocalFlags().VisitAll(func(f *pflag.Flag) {
			flags[f.Name] = map[string]any{
				"short":      f.Shorthand,
				"type":       f.Value.Type(),
				"default":    f.DefValue,
				"implicit":   f.NoOptDefVal,
				"hidden":     f.Hidden,
				"persistent": c.PersistentFlags().Lookup(f.Name) != nil,
				"deprecated": f.Deprecated != "",
			}
		})
		// Vendored pflag exposes only a setter for this parser setting.
		interspersed := reflect.ValueOf(c.Flags()).Elem().FieldByName("interspersed").Bool()
		rows[c.CommandPath()] = map[string]any{
			"use":            c.Use,
			"aliases":        c.Aliases,
			"hidden":         c.Hidden,
			"flags":          flags,
			"interspersed":   c != root && interspersed,
			"disableParsing": c.DisableFlagParsing,
		}
		for _, child := range c.Commands() {
			visit(child)
		}
	}
	visit(root)
	data, err := json.MarshalIndent(rows, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile("commands.json", append(data, '\n'), 0644); err != nil {
		t.Fatal(err)
	}
}
