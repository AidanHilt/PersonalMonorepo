package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

type promptChoice int

const (
	choiceDeny promptChoice = iota
	choiceAllowOnce
	choiceAllowSession
)

type prompter interface {
	Prompt(ctx context.Context, info capabilityInfo) (promptChoice, error)
}

type denyAllPrompter struct{}

func (denyAllPrompter) Prompt(context.Context, capabilityInfo) (promptChoice, error) {
	return choiceDeny, nil
}

func promptMessage(info capabilityInfo) string {
	reason := info.Reason
	if reason == "" {
		reason = "(no reason given)"
	}
	return fmt.Sprintf(
		"pi sandbox network approval request\nhost: %s\nport: %d\nprotocol: %s\nreason: %s",
		info.Host, info.Port, info.Protocol, reason,
	)
}

type osascriptPrompter struct {
	lookPath func(string) (string, error)
}

func (p *osascriptPrompter) Prompt(ctx context.Context, info capabilityInfo) (promptChoice, error) {
	if _, err := p.lookPath("osascript"); err != nil {
		return choiceDeny, err
	}
	script := fmt.Sprintf(
		`display dialog %s with title "pi sandbox" buttons {"Deny", "Allow once", "Allow for session"} default button "Deny"`,
		appleScriptQuote(promptMessage(info)),
	)
	out, err := exec.CommandContext(ctx, "osascript", "-e", script).Output()
	if err != nil {
		return choiceDeny, err
	}
	return parseButtonOutput(string(out)), nil
}

func appleScriptQuote(s string) string {
	s = strings.ReplaceAll(s, `\`, `\\`)
	s = strings.ReplaceAll(s, `"`, `\"`)
	s = strings.ReplaceAll(s, "\n", "\\n")
	return `"` + s + `"`
}

func parseButtonOutput(out string) promptChoice {
	switch {
	case strings.Contains(out, "Allow for session"):
		return choiceAllowSession
	case strings.Contains(out, "Allow once"):
		return choiceAllowOnce
	default:
		return choiceDeny
	}
}

type kdialogPrompter struct {
	lookPath func(string) (string, error)
}

func (p *kdialogPrompter) Prompt(ctx context.Context, info capabilityInfo) (promptChoice, error) {
	if _, err := p.lookPath("kdialog"); err != nil {
		return choiceDeny, err
	}
	cmd := exec.CommandContext(ctx, "kdialog",
		"--title", "pi sandbox",
		"--menu", promptMessage(info),
		"deny", "Deny",
		"once", "Allow once",
		"session", "Allow for session",
	)
	out, err := cmd.Output()
	if err != nil {
		return choiceDeny, err
	}
	switch strings.TrimSpace(string(out)) {
	case "once":
		return choiceAllowOnce, nil
	case "session":
		return choiceAllowSession, nil
	default:
		return choiceDeny, nil
	}
}

type tmuxPrompter struct {
	lookPath func(string) (string, error)
}

func (p *tmuxPrompter) Prompt(ctx context.Context, info capabilityInfo) (promptChoice, error) {
	if _, err := p.lookPath("tmux"); err != nil {
		return choiceDeny, err
	}

	answerFile, err := os.CreateTemp("", "pi-approval-answer-*")
	if err != nil {
		return choiceDeny, err
	}
	answerPath := answerFile.Name()
	_ = answerFile.Close()
	defer func() { _ = os.Remove(answerPath) }()

	prompt := strings.ReplaceAll(promptMessage(info), "\n", " ") + " [y=allow once / n=deny / s=allow session]: "
	template := "run-shell \"printf '%s' %1 > " + answerPath + "\""
	cmd := exec.CommandContext(ctx, "tmux", "command-prompt", "-p", prompt, template)
	if err := cmd.Run(); err != nil {
		return choiceDeny, err
	}

	ticker := time.NewTicker(200 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return choiceDeny, ctx.Err()
		case <-ticker.C:
			data, err := os.ReadFile(answerPath)
			if err != nil {
				continue
			}
			answer := strings.ToLower(strings.TrimSpace(string(data)))
			if answer == "" {
				continue
			}
			switch {
			case strings.HasPrefix(answer, "y"):
				return choiceAllowOnce, nil
			case strings.HasPrefix(answer, "s"):
				return choiceAllowSession, nil
			default:
				return choiceDeny, nil
			}
		}
	}
}

func selectPrompter(mode, goos string, lookPath func(string) (string, error), getenv func(string) string) (prompter, string, error) {
	switch mode {
	case "deny-all":
		return denyAllPrompter{}, "explicit --ui deny-all (never prompts, always denies)", nil
	case "osascript":
		return &osascriptPrompter{lookPath: lookPath}, "explicit --ui osascript", nil
	case "kdialog":
		return &kdialogPrompter{lookPath: lookPath}, "explicit --ui kdialog", nil
	case "tmux":
		return &tmuxPrompter{lookPath: lookPath}, "explicit --ui tmux (requires $TMUX to be set once a prompt is actually shown)", nil
	case "", "auto":
		overSSH := getenv("SSH_CONNECTION") != "" || getenv("SSH_TTY") != ""
		hasDisplay := getenv("DISPLAY") != "" || getenv("WAYLAND_DISPLAY") != ""
		inTmux := getenv("TMUX") != ""

		if goos == "darwin" {
			if _, err := lookPath("osascript"); err == nil {
				return &osascriptPrompter{lookPath: lookPath}, "auto: osascript prompter (darwin)", nil
			}
		}
		if goos == "linux" && hasDisplay && !overSSH {
			if _, err := lookPath("kdialog"); err == nil {
				return &kdialogPrompter{lookPath: lookPath}, "auto: kdialog prompter (DISPLAY/WAYLAND_DISPLAY set, not an SSH session)", nil
			}
		}
		if inTmux {
			if _, err := lookPath("tmux"); err == nil {
				return &tmuxPrompter{lookPath: lookPath}, "auto: tmux prompter ($TMUX set)", nil
			}
		}
		return nil, "", fmt.Errorf(
			"no approval UI available (auto): over SSH/headless, start tmux first and launch from inside it (so $TMUX is set); or pass --ui deny-all explicitly to fail closed on purpose",
		)
	default:
		return nil, "", fmt.Errorf("unknown --ui mode %q (want auto|osascript|kdialog|tmux|deny-all)", mode)
	}
}
