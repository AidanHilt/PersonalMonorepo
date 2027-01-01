package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"time"
)

const (
	maxRequestBytes = 512

	requestReadTimeout   = 5 * time.Second
	responseWriteTimeout = 5 * time.Second
	playbackTimeout      = 10 * time.Second

	maxReasonLen = 200
)

type alertRequest struct {
	Token string `json:"token"`
}

type alertResponse struct {
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
}

func decodeRequest(line []byte) (alertRequest, error) {
	var req alertRequest
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		return req, errors.New("the request is not the one fixed alert request: " + err.Error())
	}
	if req.Token == "" {
		return req, errors.New("the request carries no session token")
	}
	if len(req.Token) > 128 {
		return req, fmt.Errorf("the session token is %d bytes, at most 128 are allowed", len(req.Token))
	}
	return req, nil
}

func truncate(s string) string {
	if len(s) <= maxReasonLen {
		return s
	}
	return s[:maxReasonLen] + "…"
}
