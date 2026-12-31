package main

import (
	"context"
	"errors"
	"io"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

const (
	// ttsPlaybackMin/Max bound one playback. The allowance scales with the
	// text (ttsPlaybackPerByte) so a long readout is not cut off, and the
	// ceiling keeps a wedged synth from holding the session's helper forever.
	ttsPlaybackMin     = 40 * time.Second
	ttsPlaybackPerByte = 250 * time.Millisecond
	ttsPlaybackMax     = 3 * time.Minute

	// ttsStopGrace is how long a cancelled playback gets between the group
	// SIGTERM and the group SIGKILL.
	ttsStopGrace = 2 * time.Second

	// avDefaultRate is AVSpeechUtterance's default speaking rate. The av engine's
	// --rate is an absolute rate on that scale, which macOS clamps to 0..1.
	avDefaultRate = 0.5

	// sayDefaultWPM is `say`'s default speaking rate, in whole words per minute.
	// The say engine's --rate takes that same integer scale.
	sayDefaultWPM = 175
)

// ttsInvocation is everything one playback runs: the pinned binary, the argv
// this helper built and the text to speak. It is a value so a test can observe
// the exact invocation without starting a process.
type ttsInvocation struct {
	binary string
	argv   []string
	text   string
}

// The causes that can end one playback.
var (
	errPlaybackSettled = errors.New("the playback already finished")
	errClientGone      = errors.New("the client closed the connection")
	errPlaybackTimeout = errors.New("the playback ran out of time")
)

// ttsBound is the time one playback of textBytes is allowed.
func (s *server) ttsBound(textBytes int) time.Duration {
	if s.ttsTimeout != nil {
		return s.ttsTimeout(textBytes)
	}
	return ttsPlaybackTimeout(textBytes)
}

// ttsPlaybackTimeout scales an allowance with the text, floored and capped so
// neither a one-word reply nor a wedged synth can hold the helper.
func ttsPlaybackTimeout(textBytes int) time.Duration {
	bound := ttsPlaybackPerByte * time.Duration(textBytes)
	if bound < ttsPlaybackMin {
		bound = ttsPlaybackMin
	}
	if bound > ttsPlaybackMax {
		bound = ttsPlaybackMax
	}
	return bound
}

// startPlayback runs one playback through the pinned binary.
func (s *server) startPlayback(ctx context.Context, opts ttsOptions) error {
	inv := ttsInvocation{binary: s.ttsBin, argv: opts.argv(), text: opts.text}
	if s.play != nil {
		return s.play(ctx, inv)
	}
	return runTTS(ctx, inv)
}

// ttsFailureReason renders why a playback did not finish, from the cause that
// ended it. Nothing here can carry the spoken text: the only inputs are
// sentinels and the child's own exit status.
func ttsFailureReason(cause, err error) string {
	switch {
	case errors.Is(cause, errClientGone):
		return "the tts playback was cancelled: the client closed the connection"
	case errors.Is(cause, errPlaybackTimeout):
		return "the tts playback did not finish within its bound"
	case cause != nil:
		return "the tts playback was cancelled: the voice helper is shutting down"
	case err != nil:
		return "the pinned picrophone tts binary failed: " + truncate(err.Error())
	}
	return "the tts playback failed"
}

// runTTS runs the pinned picrophone binary's tts subcommand with the text on
// stdin, in a process group of its own so a cancelled playback takes any synth
// it forked with it. Both output streams are discarded: an engine may echo the
// text it was given, so nothing it writes reaches a log or a response.
func runTTS(ctx context.Context, inv ttsInvocation) error {
	cmd := exec.Command(inv.binary, inv.argv...)
	cmd.Stdin = strings.NewReader(inv.text)
	cmd.Stdout = io.Discard
	cmd.Stderr = io.Discard
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	waited := make(chan error, 1)
	go func() { waited <- cmd.Wait() }()

	select {
	case err := <-waited:
		return err
	case <-ctx.Done():
	}
	signalGroup(cmd.Process.Pid, syscall.SIGTERM)
	select {
	case err := <-waited:
		return err
	case <-time.After(ttsStopGrace):
		signalGroup(cmd.Process.Pid, syscall.SIGKILL)
		return <-waited
	}
}

// signalGroup signals the whole process group whose leader is pid, so a synth
// the binary forked cannot outlive its playback.
func signalGroup(pid int, signal syscall.Signal) {
	if pid <= 0 {
		return
	}
	_ = syscall.Kill(-pid, signal)
}
