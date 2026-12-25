package main

import (
	"encoding/json"
	"os"
	"reflect"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

func snapshot(root *cobra.Command, prefix string) error {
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
		// pflag exposes only a setter for this parser setting.
		interspersed := reflect.ValueOf(c.Flags()).Elem().FieldByName("interspersed").Bool()
		rows[prefix+c.CommandPath()] = map[string]any{
			"use":            c.Use,
			"aliases":        c.Aliases,
			"hidden":         c.Hidden,
			"flags":          flags,
			"interspersed":   (c != root || prefix != "") && interspersed,
			"disableParsing": c.DisableFlagParsing,
		}
		for _, child := range c.Commands() {
			visit(child)
		}
	}
	visit(root)
	data, err := json.Marshal(rows)
	if err != nil {
		return err
	}
	return os.WriteFile("commands.json", data, 0644)
}
