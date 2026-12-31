package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestMCPServerFullProtocolAndGuardrails(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("darwin", home, filepath.Join(home, "tmp"))
	reg, rawYAML, err := LoadRegistry(env)
	if err != nil {
		t.Fatalf("LoadRegistry: %v", err)
	}

	// Seed fixture files: cleanable cache, protected settings, user doc, unknown bloat.
	cacheFile := filepath.Join(home, ".claude", "cache", "item.bin")
	protectedFile := filepath.Join(home, ".claude", "settings.json")
	mixedDir := filepath.Join(home, "WorkBuddy", "2026-01", "output")
	mustWriteFile(t, cacheFile, strings.Repeat("z", 2048))
	mustWriteFile(t, protectedFile, `{"keep":true}`)
	mustWriteFile(t, filepath.Join(mixedDir, "budget.xlsx"), "spreadsheet")
	mustWriteFile(t, filepath.Join(home, ".qwen", "cache", "big.bin"), strings.Repeat("q", 4096))

	now := time.Date(2026, 12, 31, 12, 0, 0, 0, time.UTC)
	mockProc := &mockProcessProvider{
		selfPID: 500,
		procs: []RawProcess{
			{PID: 1, PPID: 0, Name: "launchd"},
			{PID: 300, PPID: 1, Name: "Antigravity", Exe: "/Applications/Antigravity.app"},
			{PID: 500, PPID: 300, Name: "ai-go"},
			{PID: 777, PPID: 1, Name: "DeepSeek Harness", Exe: "/var/folders/x/T/com.deepseek.dsh.ShipIt.1/DeepSeek", RSSBytes: 256 << 20, CreateTime: now.Add(-48 * time.Hour).UnixMilli()},
		},
	}

	scanner := &Scanner{
		Env:   env,
		Guard: NewSafetyGuard(env),
		Proc:  &ProcessGuard{Provider: mockProc, Now: func() time.Time { return now }},
		Now:   func() time.Time { return now },
	}
	cleaner := NewCleaner(env, scanner)
	srv := NewMCPServer(env, reg, rawYAML, scanner, cleaner)

	call := func(method string, id int, params any) rpcResponse {
		t.Helper()
		reqObj := map[string]any{"jsonrpc": "2.0", "id": id, "method": method}
		if params != nil {
			reqObj["params"] = params
		}
		rawReq, _ := json.Marshal(reqObj)
		resp := srv.HandleMessage(context.Background(), rawReq)
		if resp == nil {
			t.Fatalf("method %s returned nil response", method)
		}
		return *resp
	}

	// 1. Initialize & tools/list & resources/list.
	initResp := call("initialize", 1, map[string]any{"protocolVersion": mcpProtocolVersion})
	if initResp.Error != nil {
		t.Fatalf("initialize error: %+v", initResp.Error)
	}

	toolsResp := call("tools/list", 2, nil)
	toolsJSON, _ := json.Marshal(toolsResp.Result)
	for _, toolName := range []string{
		"scan_ai_storage",
		"inspect_path",
		"list_ai_processes",
		"discover_unknown_bloat",
		"create_cleanup_plan",
		"execute_cleanup_plan",
		"stop_zombie_processes",
	} {
		if !strings.Contains(string(toolsJSON), toolName) {
			t.Errorf("tools/list missing %q", toolName)
		}
	}

	resListResp := call("resources/list", 3, nil)
	resListJSON, _ := json.Marshal(resListResp.Result)
	if !strings.Contains(string(resListJSON), "mole://ai/registry") || !strings.Contains(string(resListJSON), "mole://ai/last-report") {
		t.Errorf("resources/list missing expected URIs: %s", string(resListJSON))
	}

	// Read registry resource (both mole:// and ai-cleaner:// alias).
	regRead := call("resources/read", 4, map[string]any{"uri": "mole://ai/registry"})
	if regRead.Error != nil || !strings.Contains(mustJSON(regRead.Result), "antigravity") {
		t.Errorf("registry resource read failed: %+v", regRead)
	}

	// 2. scan_ai_storage produces a plan_id.
	scanResp := call("tools/call", 5, map[string]any{
		"name":      "scan_ai_storage",
		"arguments": map[string]any{"apps": []string{"claude"}, "tiers": []int{1}},
	})
	scanText := extractMCPToolText(t, scanResp)
	var scanReport ScanReport
	if err := json.Unmarshal([]byte(scanText), &scanReport); err != nil {
		t.Fatalf("unmarshal scan_ai_storage: %v", err)
	}
	if scanReport.PlanID == "" || len(scanReport.Findings) == 0 {
		t.Fatalf("scan_ai_storage missing findings or plan_id: %+v", scanReport)
	}

	// 3. inspect_path detects user documents in WorkBuddy.
	inspectResp := call("tools/call", 6, map[string]any{
		"name":      "inspect_path",
		"arguments": map[string]any{"path": mixedDir},
	})
	if !strings.Contains(extractMCPToolText(t, inspectResp), `"has_user_docs": true`) {
		t.Errorf("inspect_path did not detect user docs")
	}

	// 4. list_ai_processes flags ancestor and ShipIt zombie.
	procResp := call("tools/call", 7, map[string]any{
		"name":      "list_ai_processes",
		"arguments": map[string]any{"include_zombies": true},
	})
	procText := extractMCPToolText(t, procResp)
	if !strings.Contains(procText, `"is_ancestor_of_cleaner": true`) || !strings.Contains(procText, `"is_zombie_shipit": true`) {
		t.Errorf("list_ai_processes missing ancestor/zombie flags: %s", procText)
	}

	// 5. discover_unknown_bloat finds .qwen.
	discResp := call("tools/call", 8, map[string]any{
		"name":      "discover_unknown_bloat",
		"arguments": map[string]any{"min_size_mb": 0.001},
	})
	if !strings.Contains(extractMCPToolText(t, discResp), ".qwen") {
		t.Errorf("discover_unknown_bloat did not find .qwen")
	}

	// 6. create_cleanup_plan rejects protected extra_path into protected list, accepts cache item.
	planResp := call("tools/call", 9, map[string]any{
		"name": "create_cleanup_plan",
		"arguments": map[string]any{
			"item_ids":    []string{scanReport.Findings[0].ID},
			"extra_paths": []string{protectedFile},
		},
	})
	var plan CleanupPlan
	if err := json.Unmarshal([]byte(extractMCPToolText(t, planResp)), &plan); err != nil {
		t.Fatalf("unmarshal create_cleanup_plan: %v", err)
	}
	if len(plan.Items) != 1 || len(plan.Protected) != 1 {
		t.Fatalf("plan items=%d protected=%d, want 1 and 1", len(plan.Items), len(plan.Protected))
	}

	// 7. execute_cleanup_plan MUST reject confirm=false.
	unconfirmed := call("tools/call", 10, map[string]any{
		"name":      "execute_cleanup_plan",
		"arguments": map[string]any{"plan_id": plan.PlanID, "confirm": false},
	})
	if !extractMCPToolIsError(t, unconfirmed) {
		t.Error("execute_cleanup_plan with confirm=false must return isError=true")
	}

	// 8. execute_cleanup_plan with confirm=true deletes cacheFile and preserves settings.json.
	execResp := call("tools/call", 11, map[string]any{
		"name":      "execute_cleanup_plan",
		"arguments": map[string]any{"plan_id": plan.PlanID, "confirm": true},
	})
	if extractMCPToolIsError(t, execResp) {
		t.Fatalf("confirmed execute_cleanup_plan returned error: %s", extractMCPToolText(t, execResp))
	}
	if _, err := os.Stat(cacheFile); !os.IsNotExist(err) {
		t.Error("cacheFile should be deleted after confirmed execute_cleanup_plan")
	}
	if _, err := os.Stat(protectedFile); err != nil {
		t.Error("protectedFile must still exist after execute_cleanup_plan")
	}

	// Replay of consumed plan_id must fail.
	replay := call("tools/call", 12, map[string]any{
		"name":      "execute_cleanup_plan",
		"arguments": map[string]any{"plan_id": plan.PlanID, "confirm": true},
	})
	if !extractMCPToolIsError(t, replay) {
		t.Error("replaying consumed plan_id must fail")
	}

	// 9. stop_zombie_processes rejects confirm=false, refuses ancestor 300, stops zombie 777.
	stopUnconfirmed := call("tools/call", 13, map[string]any{
		"name":      "stop_zombie_processes",
		"arguments": map[string]any{"pids": []int{777}, "confirm": false},
	})
	if !extractMCPToolIsError(t, stopUnconfirmed) {
		t.Error("stop_zombie_processes without confirm=true must fail")
	}

	stopResp := call("tools/call", 14, map[string]any{
		"name":      "stop_zombie_processes",
		"arguments": map[string]any{"pids": []int{300, 777}, "confirm": true},
	})
	stopText := extractMCPToolText(t, stopResp)
	if !strings.Contains(stopText, "777") || !strings.Contains(stopText, "SKIPPED (hosting current terminal)") {
		t.Errorf("stop_zombie_processes output unexpected: %s", stopText)
	}

	// 10. Verify stdio Serve loop handles newline-delimited requests cleanly.
	var in, out bytes.Buffer
	in.WriteString(`{"jsonrpc":"2.0","id":99,"method":"ping"}` + "\n")
	in.WriteString(`{"jsonrpc":"2.0","method":"notifications/initialized"}` + "\n")
	if err := srv.Serve(context.Background(), &in, &out); err != nil {
		t.Fatalf("Serve: %v", err)
	}
	if !strings.Contains(out.String(), `"id":99`) {
		t.Errorf("Serve output = %q, want ping response for id 99", out.String())
	}
}

func extractMCPToolText(t *testing.T, resp rpcResponse) string {
	t.Helper()
	m, ok := resp.Result.(map[string]any)
	if !ok {
		t.Fatalf("unexpected tool response result: %#v", resp.Result)
	}
	content, ok := m["content"].([]map[string]any)
	if !ok || len(content) == 0 {
		t.Fatalf("missing content in tool response: %#v", m)
	}
	txt, _ := content[0]["text"].(string)
	return txt
}

func extractMCPToolIsError(t *testing.T, resp rpcResponse) bool {
	t.Helper()
	m, ok := resp.Result.(map[string]any)
	if !ok {
		return true
	}
	isErr, _ := m["isError"].(bool)
	return isErr
}

func mustJSON(v any) string {
	b, _ := json.Marshal(v)
	return string(b)
}
