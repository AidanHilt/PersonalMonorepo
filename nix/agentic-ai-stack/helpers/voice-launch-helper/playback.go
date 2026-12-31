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
	ttsPlaybackMin     = 40 * time.Second
	ttsPlaybackPerByte = 250 * time.Millisecond
	ttsPlaybackMax     = 3 * time.Minute

	ttsStopGrace = 2 * time.Second

	avDefaultRate = 0.5

	sayDefaultWPM = 175
)

type ttsInvocation struct {
	binary string
	argv   []string
	text   string
}

var (
	errPlaybackSettled = errors.New("the playback already finished")
	errClientGone      = errors.New("the client closed the connection")
	errPlaybackTimeout = errors.New("the playback ran out of time")
)

func (s *server) ttsBound(textBytes int) time.Duration {
	if s.ttsTimeout != nil {
		return s.ttsTimeout(textBytes)
	}
	return ttsPlaybackTimeout(textBytes)
}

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

func (s *server) startPlayback(ctx context.Context, opts ttsOptions) error {
	inv := ttsInvocation{binary: s.ttsBin, argv: opts.argv(), text: opts.text}
	if s.play != nil {
		return s.play(ctx, inv)
	}
	return runTTS(ctx, inv)
}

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

func signalGroup(pid int, signal syscall.Signal) {
	if pid <= 0 {
		return
	}
	_ = syscall.Kill(-pid, signal)
}
