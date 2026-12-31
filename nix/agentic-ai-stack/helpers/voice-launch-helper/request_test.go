package main

import (
	"math"
	"net"
	"strings"
	"testing"
	"time"
)

func TestParseSttArgvAcceptsPicrophoneSttOptions(t *testing.T) {
	opts, err := parseSttArgv([]string{
		"stt", "--socket", "/tmp/picrophone/stt-12-34.sock",
		"--silence-ms", "900", "--locale", "en-US", "--on-device",
		"--engine", "whisper", "--model", "base.en",
	})
	if err != nil {
		t.Fatalf("parseSttArgv: %v", err)
	}
	if opts.socket != "/tmp/picrophone/stt-12-34.sock" {
		t.Errorf("socket = %q", opts.socket)
	}
	if opts.silenceMs != 900 || opts.locale != "en-US" || opts.engine != "whisper" || opts.model != "base.en" || !opts.onDevice {
		t.Errorf("options = %+v", opts)
	}
}

func TestParseSttArgvRejectsEverythingElse(t *testing.T) {
	for _, tc := range []struct {
		name string
		argv []string
	}{
		{"no arguments", nil},
		{"no subcommand", []string{"--socket", "/tmp/picrophone/stt-1-1.sock"}},
		{"other subcommand", []string{"tts", "--socket", "/tmp/x.sock"}},
		{"no socket", []string{"stt"}},
		{"unknown option", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--evil"}},
		{"an executable", []string{"stt", "/bin/sh", "--socket", "/tmp/picrophone/stt-1-1.sock"}},
		{"an app", []string{"stt", "--app", "/Applications/Picrophone.app", "--socket", "/tmp/picrophone/stt-1-1.sock"}},
		{"duplicate socket", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--socket", "/tmp/picrophone/stt-1-2.sock"}},
		{"missing value", []string{"stt", "--socket"}},
		{"silence below range", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--silence-ms", "0"}},
		{"silence above range", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--silence-ms", "60001"}},
		{"silence not a number", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--silence-ms", "1; rm -rf /"}},
		{"unknown engine", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--engine", "shell"}},
		{"locale with punctuation", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--locale", "en-US; id"}},
		{"model with a path", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--model", "../../etc/passwd"}},
		{"on-device with a value", []string{"stt", "--on-device", "yes", "--socket", "/tmp/picrophone/stt-1-1.sock"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := parseSttArgv(tc.argv); err == nil {
				t.Fatalf("parseSttArgv(%q) accepted an invalid command line", tc.argv)
			}
		})
	}
}

func TestParseSttArgvBoundsTheArgumentCount(t *testing.T) {
	argv := []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock"}
	for i := 0; i < maxArgvArgs; i++ {
		argv = append(argv, "--locale", "en")
	}
	if _, err := parseSttArgv(argv); err == nil {
		t.Fatal("parseSttArgv accepted more arguments than maxArgvArgs")
	}
}

// The only argv accepted is picrophone's own stt command line.
func TestOpenArgvPinsTheExecutableAndApp(t *testing.T) {
	if openBinary != "/usr/bin/open" {
		t.Fatalf("openBinary = %q, want the fixed /usr/bin/open", openBinary)
	}
	opts := sttOptions{socket: "/tmp/picrophone/stt-1-2.sock", silenceMs: 700, locale: "en-GB", onDevice: true, engine: "apple", model: "base"}
	argv := opts.openArgv("/nix/store/x/Picrophone.app", "/private/tmp/picrophone/stt-1-2.sock")
	want := []string{
		"-n", "/nix/store/x/Picrophone.app", "--args", "stt",
		"--socket", "/private/tmp/picrophone/stt-1-2.sock",
		"--silence-ms", "700", "--locale", "en-GB", "--on-device", "--engine", "apple", "--model", "base",
	}
	if len(argv) != len(want) {
		t.Fatalf("openArgv = %q, want %q", argv, want)
	}
	for i := range want {
		if argv[i] != want[i] {
			t.Fatalf("openArgv[%d] = %q, want %q (full: %q)", i, argv[i], want[i], argv)
		}
	}
}

func ttsRate(v float64) *float64 { return &v }

func TestParseTTSRequestAcceptsAllowListedOptions(t *testing.T) {
	for _, tc := range []struct {
		name string
		req  ttsRequest
		want []string
	}{
		{
			name: "the text alone",
			req:  ttsRequest{Text: "the deployment finished at noon"},
			want: []string{"tts"},
		},
		{
			name: "every option",
			req:  ttsRequest{Text: "the deployment finished at noon", Engine: "av", Voice: "com.apple.voice.compact.en-US.Samantha"},
			want: []string{"tts", "--engine", "av", "--voice", "com.apple.voice.compact.en-US.Samantha"},
		},
		{
			name: "auto as the engine",
			req:  ttsRequest{Text: "hello", Engine: "auto"},
			want: []string{"tts", "--engine", "auto"},
		},
		{
			name: "a configured voice and rate",
			req:  ttsRequest{Text: "hello", Engine: "av", Voice: "Samantha", Rate: ttsRate(1.3)},
			want: []string{"tts", "--engine", "av", "--voice", "Samantha", "--rate", "0.65"},
		},
		{
			name: "a factor at each end of the window",
			req:  ttsRequest{Text: "hello", Engine: "av", Rate: ttsRate(ttsRateMin)},
			want: []string{"tts", "--engine", "av", "--rate", "0.25"},
		},
		{
			name: "the engine's own baseline",
			req:  ttsRequest{Text: "hello", Engine: "av", Rate: ttsRate(1)},
			want: []string{"tts", "--engine", "av", "--rate", "0.5"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			opts, err := parseTTSRequest(&tc.req)
			if err != nil {
				t.Fatalf("parseTTSRequest: %v", err)
			}
			if opts.text != tc.req.Text {
				t.Errorf("text = %q, want the request's own text", opts.text)
			}
			if got := strings.Join(opts.argv(), " "); got != strings.Join(tc.want, " ") {
				t.Errorf("argv = %q, want %q", opts.argv(), tc.want)
			}
		})
	}
}

func TestParseTTSRequestRejectsEverythingElse(t *testing.T) {
	for _, tc := range []struct {
		name string
		req  *ttsRequest
	}{
		{"no request", nil},
		{"empty text", &ttsRequest{Text: ""}},
		{"blank text", &ttsRequest{Text: " \n\t "}},
		{"text past the bound", &ttsRequest{Text: strings.Repeat("a", maxTTSBytes+1)}},
		{"a NUL byte in the text", &ttsRequest{Text: "hello\x00world"}},
		{"invalid UTF-8", &ttsRequest{Text: "hello\xff"}},
		{"an engine outside the list", &ttsRequest{Text: "hi", Engine: "open"}},
		{"an engine that is a command line", &ttsRequest{Text: "hi", Engine: "say --volume 0"}},
		{"an engine with a path", &ttsRequest{Text: "hi", Engine: "/bin/sh"}},
		{"a voice that is a path", &ttsRequest{Text: "hi", Voice: "../../bin/sh"}},
		{"a voice with punctuation", &ttsRequest{Text: "hi", Voice: "Samantha; rm -rf /"}},
		{"a voice past the bound", &ttsRequest{Text: "hi", Voice: strings.Repeat("v", 65)}},
		{"a rate below the window", &ttsRequest{Text: "hi", Rate: ttsRate(ttsRateMin - 0.01)}},
		{"a rate past the window", &ttsRequest{Text: "hi", Rate: ttsRate(ttsRateMax + 0.01)}},
		{"a negative rate", &ttsRequest{Text: "hi", Rate: ttsRate(-1)}},
		{"a zero rate", &ttsRequest{Text: "hi", Rate: ttsRate(0)}},
		{"a rate that is not a number", &ttsRequest{Text: "hi", Rate: ttsRate(math.NaN())}},
		{"an infinite rate", &ttsRequest{Text: "hi", Rate: ttsRate(math.Inf(1))}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := parseTTSRequest(tc.req); err == nil {
				t.Fatalf("parseTTSRequest(%+v) accepted an invalid playback request", tc.req)
			}
		})
	}
}

// The text travels on stdin only, never in the argv the helper builds.
func TestTTSArgvPinsTheSubcommandAndKeepsTheTextOffIt(t *testing.T) {
	if ttsBinaryName != "picrophone" {
		t.Fatalf("ttsBinaryName = %q, want the fixed picrophone CLI", ttsBinaryName)
	}
	const spoken = "a spoken secret"
	opts := ttsOptions{text: spoken, engine: "av", voice: "Vivian", rate: 1.3}
	argv := opts.argv()
	if len(argv) == 0 || argv[0] != "tts" {
		t.Fatalf("argv = %q, want the fixed tts subcommand first", argv)
	}
	if !strings.Contains(strings.Join(argv, " "), "--rate 0.65") {
		t.Fatalf("argv = %q, want the validated rate in the engine's own units on it", argv)
	}
	for _, arg := range argv {
		if strings.Contains(arg, spoken) {
			t.Fatalf("argv = %q carries the spoken text", argv)
		}
		if strings.ContainsAny(arg, "/\n\x00") {
			t.Fatalf("argv = %q carries a path or a control byte", argv)
		}
	}
}

// The one rate a request names is a multiple of each engine's own default; the
// engines do not share a scale.
func TestTTSArgvSpeaksEachEngineAtItsOwnRate(t *testing.T) {
	for _, tc := range []struct {
		name   string
		engine string
		factor float64
		want   string
	}{
		{"the av default is an absolute 0.5", "av", 1, "0.5"},
		{"1.3x the av default is 0.65", "av", 1.3, "0.65"},
		{"half the av default is 0.25", "av", ttsRateMin, "0.25"},
		{"double the av default is the 1.0 ceiling macOS clamps to", "av", ttsRateMax, "1"},
		{"the say default is 175 words per minute", "say", 1, "175"},
		{"1.3x the say default rounds to a whole 228", "say", 1.3, "228"},
		{"half the say default rounds to a whole 88", "say", ttsRateMin, "88"},
		{"double the say default is 350 words per minute", "say", ttsRateMax, "350"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := nativeRate(tc.engine, tc.factor)
			if !ok || got != tc.want {
				t.Fatalf("nativeRate(%q, %g) = %q, %v; want %q, true", tc.engine, tc.factor, got, ok, tc.want)
			}
			argv := ttsOptions{text: "hello", engine: tc.engine, rate: tc.factor}.argv()
			if got := strings.Join(argv, " "); got != "tts --engine "+tc.engine+" --rate "+tc.want {
				t.Fatalf("argv = %q, want the translated rate on it", got)
			}
		})
	}

	// No scale to translate into means no --rate at all.
	for _, tc := range []struct {
		name   string
		engine string
	}{
		{"qwen has no rate control", "qwen"},
		{"auto may resolve to an engine with none", "auto"},
		{"an unpinned engine may resolve to one", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got, ok := nativeRate(tc.engine, 1.3); ok {
				t.Fatalf("nativeRate(%q, 1.3) = %q, true; want no rate", tc.engine, got)
			}
			argv := ttsOptions{text: "hello", engine: tc.engine, rate: 1.3}.argv()
			for _, arg := range argv {
				if arg == "--rate" {
					t.Fatalf("argv = %q carries a rate the engine has no scale for", argv)
				}
			}
		})
	}

	t.Run("no rate at all builds none", func(t *testing.T) {
		if got := strings.Join(ttsOptions{text: "hello", engine: "av"}.argv(), " "); got != "tts --engine av" {
			t.Fatalf("argv = %q, want no rate", got)
		}
	})
}

func TestTTSTimeoutScalesWithTheTextAndStaysBounded(t *testing.T) {
	if got := ttsPlaybackTimeout(1); got != ttsPlaybackMin {
		t.Errorf("ttsPlaybackTimeout(1) = %s, want the floor %s", got, ttsPlaybackMin)
	}
	if got := ttsPlaybackTimeout(400); got != 100*time.Second {
		t.Errorf("ttsPlaybackTimeout(400) = %s, want 100s", got)
	}
	if got := ttsPlaybackTimeout(maxTTSBytes); got != ttsPlaybackMax {
		t.Errorf("ttsPlaybackTimeout(maxTTSBytes) = %s, want the ceiling %s", got, ttsPlaybackMax)
	}
}

// readRequestLine must not wait forever on a client that connects and says
// nothing.
func TestReadRequestLineTimesOut(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	start := time.Now()
	if _, err := readRequestLine(server, maxRequestBytes); err == nil {
		t.Fatal("readRequestLine accepted a request that was never written")
	}
	if elapsed := time.Since(start); elapsed > requestReadTimeout+2*time.Second {
		t.Fatalf("readRequestLine waited %s, want it bounded by %s", elapsed, requestReadTimeout)
	}
}
