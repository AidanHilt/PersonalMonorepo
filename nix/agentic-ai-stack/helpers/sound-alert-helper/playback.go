package main

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

const stderrTailLimit = 2048

var runPlaybackCommand = func(ctx context.Context, binary string, argv []string) (string, error) {
	cmd := exec.CommandContext(ctx, binary, argv...)
	stderr := &boundedBuffer{limit: stderrTailLimit}
	cmd.Stderr = stderr
	err := cmd.Run()
	return stderr.excerpt(), err
}

func playAlert(ctx context.Context, binary string, sounds []string) error {
	for _, sound := range sounds {
		if err := playSound(ctx, binary, sound); err != nil {
			return err
		}
	}
	return nil
}

func playSound(ctx context.Context, binary, sound string) error {
	ctx, cancel := context.WithTimeout(ctx, playbackTimeout)
	defer cancel()
	tail, err := runPlaybackCommand(ctx, binary, []string{sound})
	if err == nil {
		return nil
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return fmt.Errorf("%s %s produced no completion within %s", binary, sound, playbackTimeout)
	}
	reason := binary + " " + sound + " " + describeExit(err)
	if tail != "" {
		reason += ": " + tail
	}
	return errors.New(truncate(reason))
}

func describeExit(err error) string {
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		if code := exitErr.ExitCode(); code >= 0 {
			return fmt.Sprintf("exited with status %d", code)
		}
		return fmt.Sprintf("was killed by %s", exitErr.ProcessState.String())
	}
	return "could not run: " + err.Error()
}

type boundedBuffer struct {
	kept    []byte
	dropped bool
	limit   int
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	b.kept = append(b.kept, p...)
	if over := len(b.kept) - b.limit; over > 0 {
		b.kept = b.kept[over:]
		b.dropped = true
	}
	return len(p), nil
}

func (b *boundedBuffer) excerpt() string {
	flat := strings.Join(strings.Fields(string(b.kept)), " ")
	if flat == "" {
		return ""
	}
	if len(flat) > maxReasonLen {
		flat = flat[len(flat)-maxReasonLen:]
	}
	if b.dropped {
		return "…" + flat
	}
	return flat
}
