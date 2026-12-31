package main

// capabilityInfo mirrors the "request" object of nono's webhook v1 body.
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

// webhookRequest is the body nono POSTs to the approval webhook.
type webhookRequest struct {
	Backend string         `json:"backend"`
	Request capabilityInfo `json:"request"`
}

// webhookResponse is the helper's reply; Reason is set only for "denied".
type webhookResponse struct {
	Decision string `json:"decision"`
	Reason   string `json:"reason,omitempty"`
}

// decision is the internal result of one approval request.
type decision struct {
	Type   string // "granted", "denied", or "granted_session"
	Reason string
}

// startupInfo is the JSON line printed once listening, so the launcher can
// read back the webhook URL for the generated nono profile.
type startupInfo struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
	URL   string `json:"url"`
}
