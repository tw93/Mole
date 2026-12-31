package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
)

const (
	mcpProtocolVersion = "2024-11-05"
	mcpServerName      = "mole-ai"
	mcpServerVersion   = "1.0.0"
)

// MCPServer implements a JSON-RPC 2.0 Model Context Protocol server over stdio
// so LLM agents can inspect AI storage, check locks/RAM, preview a validated
// plan, and execute safe targeted cleanups.
type MCPServer struct {
	Env        PathEnv
	Registry   *Registry
	RawRegYAML string
	Scanner    *Scanner
	Cleaner    *Cleaner

	mu         sync.Mutex
	lastScan   *ScanReport
	lastReport any
}

// NewMCPServer constructs an MCPServer backed by the provided components.
func NewMCPServer(env PathEnv, reg *Registry, rawYAML string, scanner *Scanner, cleaner *Cleaner) *MCPServer {
	if scanner == nil {
		scanner = NewScanner(env)
	}
	if cleaner == nil {
		cleaner = NewCleaner(env, scanner)
	}
	return &MCPServer{
		Env:        env,
		Registry:   reg,
		RawRegYAML: rawYAML,
		Scanner:    scanner,
		Cleaner:    cleaner,
	}
}

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// Serve runs the newline-delimited JSON-RPC 2.0 loop over in/out until EOF or ctx cancellation.
func (s *MCPServer) Serve(ctx context.Context, in io.Reader, out io.Writer) error {
	reader := bufio.NewReader(in)
	enc := json.NewEncoder(out)
	enc.SetEscapeHTML(false)

	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			trimmed := strings.TrimSpace(string(line))
			if trimmed != "" {
				resp := s.HandleMessage(ctx, []byte(trimmed))
				if resp != nil {
					if writeErr := enc.Encode(resp); writeErr != nil {
						return writeErr
					}
				}
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}

// HandleMessage processes one JSON-RPC request and returns a response (or nil for notifications).
func (s *MCPServer) HandleMessage(ctx context.Context, payload []byte) *rpcResponse {
	var req rpcRequest
	if err := json.Unmarshal(payload, &req); err != nil {
		return &rpcResponse{
			JSONRPC: "2.0",
			Error:   &rpcError{Code: -32700, Message: "parse error: " + err.Error()},
		}
	}

	// JSON-RPC notifications have no ID and expect no response.
	if len(req.ID) == 0 || string(req.ID) == "null" {
		if strings.HasPrefix(req.Method, "notifications/") {
			return nil
		}
	}

	switch req.Method {
	case "initialize":
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result: map[string]any{
				"protocolVersion": mcpProtocolVersion,
				"capabilities": map[string]any{
					"tools":     map[string]any{},
					"resources": map[string]any{},
				},
				"serverInfo": map[string]any{
					"name":    mcpServerName,
					"version": mcpServerVersion,
				},
			},
		}

	case "ping":
		return &rpcResponse{JSONRPC: "2.0", ID: req.ID, Result: map[string]any{}}

	case "tools/list":
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result:  map[string]any{"tools": mcpToolDefinitions()},
		}

	case "tools/call":
		return s.handleToolCall(ctx, req.ID, req.Params)

	case "resources/list":
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result: map[string]any{
				"resources": []map[string]any{
					{
						"uri":         "mole://ai/registry",
						"name":        "AI Cleaner Registry",
						"description": "Active declarative AI tool cleanup ruleset (registry.yaml + user overrides)",
						"mimeType":    "text/yaml",
					},
					{
						"uri":         "mole://ai/last-report",
						"name":        "Last AI Cleaner Report",
						"description": "Most recent AI storage scan or cleanup summary JSON",
						"mimeType":    "application/json",
					},
				},
			},
		}

	case "resources/read":
		return s.handleResourceRead(req.ID, req.Params)

	default:
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Error:   &rpcError{Code: -32601, Message: "method not found: " + req.Method},
		}
	}
}

func (s *MCPServer) handleToolCall(ctx context.Context, id json.RawMessage, rawParams json.RawMessage) *rpcResponse {
	var params struct {
		Name      string          `json:"name"`
		Arguments json.RawMessage `json:"arguments"`
	}
	if err := json.Unmarshal(rawParams, &params); err != nil {
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      id,
			Error:   &rpcError{Code: -32602, Message: "invalid tools/call params: " + err.Error()},
		}
	}

	result, isErr := s.dispatchTool(ctx, params.Name, params.Arguments)
	encoded, _ := json.MarshalIndent(result, "", "  ")
	return &rpcResponse{
		JSONRPC: "2.0",
		ID:      id,
		Result: map[string]any{
			"content": []map[string]any{
				{
					"type": "text",
					"text": string(encoded),
				},
			},
			"isError": isErr,
		},
	}
}

func (s *MCPServer) dispatchTool(ctx context.Context, name string, rawArgs json.RawMessage) (any, bool) {
	if len(rawArgs) == 0 {
		rawArgs = []byte("{}")
	}

	switch name {
	case "scan_ai_storage":
		var args struct {
			Apps       []string `json:"apps"`
			Tiers      []int    `json:"tiers"`
			IncludeTmp *bool    `json:"include_tmp"`
			Deep       bool     `json:"deep"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		tiers := make([]Tier, 0, len(args.Tiers))
		for _, t := range args.Tiers {
			if t >= 1 && t <= 3 {
				tiers = append(tiers, Tier(t))
			}
		}
		includeTmp := true
		if args.IncludeTmp != nil {
			includeTmp = *args.IncludeTmp
		}
		report, err := s.Scanner.Scan(ctx, s.Registry, ScanOptions{
			Apps:       args.Apps,
			Tiers:      tiers,
			IncludeTmp: includeTmp,
			Deep:       args.Deep,
		})
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		// Generate a short-lived plan_id covering the safe actionable items.
		if plan, planErr := s.Cleaner.CreatePlan(ctx, s.Registry, report, nil, nil, nil); planErr == nil {
			report.PlanID = plan.PlanID
		}
		s.mu.Lock()
		s.lastScan = report
		s.lastReport = report
		s.mu.Unlock()
		_ = SaveLastReport(s.Env, report)
		return report, false

	case "inspect_path":
		var args struct {
			Path     string `json:"path"`
			MaxDepth int    `json:"max_depth"`
			TopN     int    `json:"top_n"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil || strings.TrimSpace(args.Path) == "" {
			return map[string]string{"error": "path is required"}, true
		}
		res, err := s.Scanner.InspectPath(ctx, args.Path, args.MaxDepth, args.TopN)
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		return res, false

	case "list_ai_processes":
		var args struct {
			IncludeZombies *bool `json:"include_zombies"`
		}
		_ = json.Unmarshal(rawArgs, &args)
		procs, err := s.Scanner.Proc.ListAIProcesses(ctx, s.Registry, true)
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		includeZombies := true
		if args.IncludeZombies != nil {
			includeZombies = *args.IncludeZombies
		}
		if !includeZombies {
			filtered := make([]ProcessInfo, 0, len(procs))
			for _, p := range procs {
				if !p.IsZombieShipIt && !p.IsStaleDaemon {
					filtered = append(filtered, p)
				}
			}
			procs = filtered
		}
		return map[string]any{"processes": procs, "count": len(procs)}, false

	case "discover_unknown_bloat":
		var args struct {
			MinSizeMB float64 `json:"min_size_mb"`
		}
		_ = json.Unmarshal(rawArgs, &args)
		minBytes := int64(50 * 1024 * 1024)
		if args.MinSizeMB > 0 {
			minBytes = int64(args.MinSizeMB * 1024 * 1024)
		}
		entries, err := s.Scanner.DiscoverUnknownBloat(ctx, s.Registry, minBytes)
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		return map[string]any{"entries": entries, "count": len(entries)}, false

	case "create_cleanup_plan":
		var args struct {
			ItemIDs    []string `json:"item_ids"`
			ExtraPaths []string `json:"extra_paths"`
			QuitApps   []string `json:"quit_apps"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		s.mu.Lock()
		scan := s.lastScan
		s.mu.Unlock()
		if scan == nil && len(args.ExtraPaths) == 0 {
			var err error
			scan, err = s.Scanner.Scan(ctx, s.Registry, ScanOptions{
				Tiers:      []Tier{TierCaches, TierSessions, TierMemory},
				IncludeTmp: true,
			})
			if err != nil {
				return map[string]string{"error": err.Error()}, true
			}
			s.mu.Lock()
			s.lastScan = scan
			s.mu.Unlock()
		}
		plan, err := s.Cleaner.CreatePlan(ctx, s.Registry, scan, args.ItemIDs, args.ExtraPaths, args.QuitApps)
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		return plan, false

	case "execute_cleanup_plan":
		var args struct {
			PlanID  string `json:"plan_id"`
			Confirm bool   `json:"confirm"`
			DryRun  bool   `json:"dry_run"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		if !args.DryRun && !args.Confirm {
			return map[string]string{
				"error": "confirmation required: execute_cleanup_plan requires confirm: true after showing the preview to the user",
			}, true
		}
		plan, err := s.Cleaner.Plans.Get(args.PlanID)
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		res, err := s.Cleaner.ExecutePlan(ctx, s.Registry, plan, CleanOptions{
			DryRun:     args.DryRun,
			QuitLocked: len(plan.QuitApps) > 0,
		})
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		if !args.DryRun {
			s.Cleaner.Plans.Consume(args.PlanID)
		}
		s.mu.Lock()
		s.lastReport = res
		s.mu.Unlock()
		return res, false

	case "stop_zombie_processes":
		var args struct {
			PIDs    []int32 `json:"pids"`
			Confirm bool    `json:"confirm"`
			Force   bool    `json:"force"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		if !args.Confirm {
			return map[string]string{
				"error": "confirmation required: stop_zombie_processes requires confirm: true",
			}, true
		}
		stopped, reclaimed, notes, err := s.Scanner.Proc.StopZombies(ctx, s.Registry, args.PIDs, false, args.Force)
		if err != nil {
			return map[string]string{"error": err.Error()}, true
		}
		return map[string]any{
			"stopped_pids":    stopped,
			"ram_freed_bytes": reclaimed,
			"ram_freed_mb":    float64(reclaimed) / (1024 * 1024),
			"notes":           notes,
		}, false

	default:
		return map[string]string{"error": fmt.Sprintf("unknown tool %q", name)}, true
	}
}

func (s *MCPServer) handleResourceRead(id json.RawMessage, rawParams json.RawMessage) *rpcResponse {
	var params struct {
		URI string `json:"uri"`
	}
	if err := json.Unmarshal(rawParams, &params); err != nil {
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      id,
			Error:   &rpcError{Code: -32602, Message: "invalid resources/read params: " + err.Error()},
		}
	}

	switch params.URI {
	case "mole://ai/registry", "ai-cleaner://registry":
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      id,
			Result: map[string]any{
				"contents": []map[string]any{
					{
						"uri":      params.URI,
						"mimeType": "text/yaml",
						"text":     s.RawRegYAML,
					},
				},
			},
		}

	case "mole://ai/last-report", "ai-cleaner://last-report":
		var text string
		s.mu.Lock()
		inMem := s.lastReport
		s.mu.Unlock()
		if inMem != nil {
			data, _ := json.MarshalIndent(inMem, "", "  ")
			text = string(data)
		} else {
			loaded, err := LoadLastReport(s.Env)
			if err != nil {
				return &rpcResponse{
					JSONRPC: "2.0",
					ID:      id,
					Error:   &rpcError{Code: -32000, Message: err.Error()},
				}
			}
			text = loaded
		}
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      id,
			Result: map[string]any{
				"contents": []map[string]any{
					{
						"uri":      params.URI,
						"mimeType": "application/json",
						"text":     text,
					},
				},
			},
		}

	default:
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      id,
			Error:   &rpcError{Code: -32602, Message: "unknown resource URI: " + params.URI},
		}
	}
}

func mcpToolDefinitions() []map[string]any {
	return []map[string]any{
		{
			"name":        "scan_ai_storage",
			"description": "Read-only audit of caches, logs, sessions, memory, and temp files across registered local AI tools, returning sizes, lock status, and a short-lived plan_id.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"apps":        map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"tiers":       map[string]any{"type": "array", "items": map[string]any{"type": "integer", "enum": []int{1, 2, 3}}},
					"include_tmp": map[string]any{"type": "boolean"},
					"deep":        map[string]any{"type": "boolean"},
				},
			},
		},
		{
			"name":        "inspect_path",
			"description": "Read-only bounded directory inspection distinguishing user documents from caches and SQLite databases before planning a cleanup.",
			"inputSchema": map[string]any{
				"type":     "object",
				"required": []string{"path"},
				"properties": map[string]any{
					"path":      map[string]any{"type": "string"},
					"max_depth": map[string]any{"type": "integer"},
					"top_n":     map[string]any{"type": "integer"},
				},
			},
		},
		{
			"name":        "list_ai_processes",
			"description": "Read-only list of running AI apps, daemons, and zombie processes with PID, PPID, RAM, uptime, ancestor hosting flag, and open DB paths.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"include_zombies": map[string]any{"type": "boolean"},
				},
			},
		},
		{
			"name":        "discover_unknown_bloat",
			"description": "Read-only TCC-safe depth-1 scan for large unregistered dotfiles and application caches.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"min_size_mb": map[string]any{"type": "number"},
				},
			},
		},
		{
			"name":        "create_cleanup_plan",
			"description": "Read-only validation against the Never-Delete Allowlist, open-handle locks, and ancestor protection, returning a signed short-lived plan_id and exact preview.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"item_ids":    map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"extra_paths": map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"quit_apps":   map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				},
			},
		},
		{
			"name":        "execute_cleanup_plan",
			"description": "Destructive execution of a validated plan_id. Requires confirm: true after user approval and rejects expired (>5 min) or unconfirmed plans.",
			"inputSchema": map[string]any{
				"type":     "object",
				"required": []string{"plan_id", "confirm"},
				"properties": map[string]any{
					"plan_id": map[string]any{"type": "string"},
					"confirm": map[string]any{"type": "boolean"},
					"dry_run": map[string]any{"type": "boolean"},
				},
			},
		},
		{
			"name":        "stop_zombie_processes",
			"description": "Destructive stop for verified non-ancestor zombie/stale AI processes. Requires confirm: true.",
			"inputSchema": map[string]any{
				"type":     "object",
				"required": []string{"pids", "confirm"},
				"properties": map[string]any{
					"pids":    map[string]any{"type": "array", "items": map[string]any{"type": "integer"}},
					"confirm": map[string]any{"type": "boolean"},
					"force":   map[string]any{"type": "boolean"},
				},
			},
		},
	}
}
