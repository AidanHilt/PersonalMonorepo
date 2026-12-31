package main

type capabilityInfo struct {
	CapabilityType string   `json:"capability_type"`
	RequestID      string   `json:"request_id"`
	SessionID      string   `json:"session_id"`
	Host           string   `json:"host"`
	Port           int      `json:"port"`
	Protocol       string   `json:"protocol"`
	ResolvedIPs    []string `json:"resolved_ips"`
	Reason         string   `json:"reason"`
	ChildPID       int      `json:"child_pid"`
}

type webhookRequest struct {
	Backend string         `json:"backend"`
	Request capabilityInfo `json:"request"`
}

type webhookResponse struct {
	Decision string `json:"decision"`
	Reason   string `json:"reason,omitempty"`
}

type decision struct {
	Type   string // "granted", "denied", or "granted_session"
	Reason string
}

type startupInfo struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
	URL   string `json:"url"`
}
