package config

import (
	"testing"
	"time"

	"github.com/spf13/cobra"
	"github.com/spf13/viper"
)

func TestDesktopEmptyProgram(t *testing.T) {
	tests := []struct {
		name    string
		timeout string
		program string
		want    time.Duration
	}{
		{name: "off by default", want: 0},
		{name: "enabled", timeout: "15m", program: "brave", want: 15 * time.Minute},
		{name: "without program", timeout: "15m", want: 0},
		{name: "program looks like a flag", timeout: "15m", program: "-c", want: 0},
		{name: "program with spaces", timeout: "15m", program: "brave stop", want: 0},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			viper.Reset()
			defer viper.Reset()

			configuration := Desktop{}
			if err := configuration.Init(&cobra.Command{Use: "test"}); err != nil {
				t.Fatal(err)
			}
			if tt.timeout != "" {
				viper.Set("desktop.empty_timeout", tt.timeout)
			}
			viper.Set("desktop.empty_program", tt.program)
			configuration.Set()

			if configuration.EmptyTimeout != tt.want {
				t.Fatalf("EmptyTimeout = %v, want %v", configuration.EmptyTimeout, tt.want)
			}
		})
	}
}
