package main

import (
	"errors"
	"fmt"
	"math"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// maxRequestBytes bounds the whole request line. A stt launch keeps the
	// tighter maxSttRequestBytes below; the headroom exists only for spoken
	// text, which is bounded separately by maxTTSBytes.
	maxRequestBytes    = maxTTSBytes + 4096
	maxSttRequestBytes = 4096
	maxArgvArgs        = 16

	// maxTTSBytes bounds the spoken text one request may carry. It travels on
	// the request line and on the child's stdin, never in argv.
	maxTTSBytes = 32 * 1024

	// ttsRateMin/ttsRateMax bound the rate a request may name, as a multiple of
	// the engine's own default speaking rate (1.0). A request never carries a
	// backend's own units: nativeRate translates this one factor below. The
	// stack's own default factor lives with the extension, not here.
	ttsRateMin = 0.5
	ttsRateMax = 2.0
)

// localePattern is a BCP-47-shaped tag, bounded so a request cannot smuggle
// anything but a locale through --locale.
var localePattern = regexp.MustCompile(`^[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8})*$`)

// modelPattern is a WhisperKit model identifier.
var modelPattern = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)

// ttsVoicePattern is an AVSpeech voice identifier or a Qwen3 speaker id. It is
// bounded and character-restricted so nothing but a voice name can travel in
// the one argument a request influences.
var ttsVoicePattern = regexp.MustCompile(`^[A-Za-z0-9 ._:-]{1,64}$`)

// launchRequest is the one JSON object a client may send. Exactly one of Argv
// (a stt launch) and TTS (a playback) is set.
type launchRequest struct {
	Token string      `json:"token"`
	Argv  []string    `json:"argv,omitempty"`
	TTS   *ttsRequest `json:"tts,omitempty"`
}

// ttsRequest is one bounded playback request. The text is spoken; it never
// reaches this helper's argv, its environment, a file or a log. Rate is a
// multiple of the engine's own default speaking rate, and a pointer so an
// absent rate stays distinguishable from 0 and absent from the argv the helper
// builds.
type ttsRequest struct {
	Text   string   `json:"text"`
	Engine string   `json:"engine,omitempty"`
	Voice  string   `json:"voice,omitempty"`
	Rate   *float64 `json:"rate,omitempty"`
}

// launchResponse is this helper's reply; Error is only ever set on
// OK == false and is bounded before it is written.
type launchResponse struct {
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
}

// ttsOptions is the validated subset of picrophone's `tts` command line.
type ttsOptions struct {
	text   string
	engine string
	voice  string
	// rate is the request's multiple of the engine's own default speaking rate,
	// or 0 when the request named none, which leaves that default in place.
	rate float64
}

// sttOptions is the validated subset of picrophone's `stt` command line.
type sttOptions struct {
	socket    string
	silenceMs int
	locale    string
	engine    string
	model     string
	onDevice  bool
}

// parseSttArgv accepts exactly picrophone's `stt` command line, in the shape
// mac.ts builds it, and refuses every token it does not name.
func parseSttArgv(argv []string) (sttOptions, error) {
	var opts sttOptions
	if len(argv) == 0 {
		return opts, errors.New("the launch request carries no arguments")
	}
	if len(argv) > maxArgvArgs {
		return opts, fmt.Errorf("the launch request carries %d arguments, at most %d are allowed", len(argv), maxArgvArgs)
	}
	if argv[0] != "stt" {
		return opts, fmt.Errorf("subcommand %q is not \"stt\"", truncate(argv[0]))
	}
	seen := make(map[string]bool, len(argv))
	value := func(i int, token string) (string, error) {
		if i+1 >= len(argv) {
			return "", fmt.Errorf("%s requires a value", token)
		}
		return argv[i+1], nil
	}
	for i := 1; i < len(argv); i++ {
		token := argv[i]
		switch token {
		case "--socket", "--silence-ms", "--locale", "--engine", "--model", "--on-device":
		default:
			return opts, fmt.Errorf("argument %q is not a picrophone stt option", truncate(token))
		}
		if seen[token] {
			return opts, fmt.Errorf("%s is given more than once", token)
		}
		seen[token] = true
		switch token {
		case "--on-device":
			opts.onDevice = true
		case "--socket":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			opts.socket = v
			i++
		case "--silence-ms":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			ms, err := strconv.Atoi(v)
			if err != nil || ms < 1 || ms > 60000 {
				return opts, fmt.Errorf("--silence-ms %q is not a value between 1 and 60000", truncate(v))
			}
			opts.silenceMs = ms
			i++
		case "--locale":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			if !localePattern.MatchString(v) {
				return opts, fmt.Errorf("--locale %q is not a locale tag", truncate(v))
			}
			opts.locale = v
			i++
		case "--engine":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			if v != "apple" && v != "whisper" {
				return opts, fmt.Errorf("--engine %q is not apple or whisper", truncate(v))
			}
			opts.engine = v
			i++
		case "--model":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			if !modelPattern.MatchString(v) {
				return opts, fmt.Errorf("--model %q is not a model identifier", truncate(v))
			}
			opts.model = v
			i++
		}
	}
	if opts.socket == "" {
		return opts, errors.New("the launch request carries no --socket")
	}
	return opts, nil
}

// argv builds the argv handed to the pinned picrophone binary: the fixed
// `tts` subcommand, then the allow-listed options, with any rate already
// translated into the units the named engine takes. The text is never here --
// it travels on the child's stdin.
func (o ttsOptions) argv() []string {
	argv := []string{"tts"}
	if o.engine != "" {
		argv = append(argv, "--engine", o.engine)
	}
	if o.voice != "" {
		argv = append(argv, "--voice", o.voice)
	}
	if native, ok := nativeRate(o.engine, o.rate); ok {
		argv = append(argv, "--rate", native)
	}
	return argv
}

// nativeRate translates one request's rate factor into the value the named
// engine's own --rate takes. The engines do not share a scale: av takes an
// absolute AVSpeechUtterance rate (default 0.5, clamped to 0..1), say whole words
// per minute (default 175). qwen and an unpinned engine take no rate at all.
func nativeRate(engine string, factor float64) (string, bool) {
	if factor <= 0 {
		return "", false
	}
	switch engine {
	case "av":
		rate := math.Min(factor*avDefaultRate, 1)
		return strconv.FormatFloat(math.Round(rate*1000)/1000, 'f', -1, 64), true
	case "say":
		return strconv.Itoa(int(math.Round(factor * sayDefaultWPM))), true
	default:
		return "", false
	}
}

// engineName is the engine as a message names it: picrophone's own `auto` when
// the request pinned none.
func engineName(engine string) string {
	if engine == "" {
		return "auto"
	}
	return engine
}

// parseTTSRequest accepts one bounded playback request and refuses everything
// it does not name: no engine outside the fixed list, no voice that is not a
// voice name, no text past the bound.
func parseTTSRequest(req *ttsRequest) (ttsOptions, error) {
	var opts ttsOptions
	if req == nil {
		return opts, errors.New("the request carries no tts playback")
	}
	if strings.ContainsRune(req.Text, 0) {
		return opts, errors.New("the tts request carries a NUL byte")
	}
	if !utf8.ValidString(req.Text) {
		return opts, errors.New("the tts text is not valid UTF-8")
	}
	if strings.TrimSpace(req.Text) == "" {
		return opts, errors.New("the tts request carries no text")
	}
	if len(req.Text) > maxTTSBytes {
		return opts, fmt.Errorf("the tts text is %d bytes, at most %d are allowed", len(req.Text), maxTTSBytes)
	}
	switch req.Engine {
	case "", "auto", "av", "say", "qwen":
		opts.engine = req.Engine
	default:
		return opts, fmt.Errorf("tts engine %q is not one of auto, av, say or qwen", truncate(req.Engine))
	}
	if req.Voice != "" {
		if !ttsVoicePattern.MatchString(req.Voice) {
			return opts, fmt.Errorf("tts voice %q is not a voice identifier", truncate(req.Voice))
		}
		opts.voice = req.Voice
	}
	if req.Rate != nil {
		// The factor window is the one the extension normalizes into, whatever
		// engine the request names: the units a backend takes are nativeRate's.
		rate := *req.Rate
		if math.IsNaN(rate) || math.IsInf(rate, 0) || rate < ttsRateMin || rate > ttsRateMax {
			return opts, fmt.Errorf("tts rate %g is not between %g and %g", rate, ttsRateMin, ttsRateMax)
		}
		opts.rate = rate
	}
	opts.text = req.Text
	return opts, nil
}

// openArgv builds the argv handed to /usr/bin/open: the fixed app bundle
// first, then the validated options. Nothing here comes from a request except
// already-validated values.
func (o sttOptions) openArgv(app, socketPath string) []string {
	argv := []string{"-n", app, "--args", "stt", "--socket", socketPath}
	if o.silenceMs > 0 {
		argv = append(argv, "--silence-ms", strconv.Itoa(o.silenceMs))
	}
	if o.locale != "" {
		argv = append(argv, "--locale", o.locale)
	}
	if o.onDevice {
		argv = append(argv, "--on-device")
	}
	if o.engine != "" {
		argv = append(argv, "--engine", o.engine)
	}
	if o.model != "" {
		argv = append(argv, "--model", o.model)
	}
	return argv
}
