package core

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"os"
	"slices"
	"testing"
)

func TestExtensionRejectedConfigRestoresRunningGroups(t *testing.T) {
	home, names, ready := C.Path.HomeDir(), slices.Clone(config.GetProxyNameList()), isInit.Swap(true)
	C.SetHomeDir(t.TempDir())
	t.Cleanup(func() { C.SetHomeDir(home); config.SetProxyNameList(names); isInit.Store(ready) })
	withCurrentConfig(t, nil)
	keepTunnel(t)
	const base = `tun: {enable: false}
proxy-providers:
  sample:
    type: inline
    payload:
      - {name: first, type: socks5, server: 203.0.113.1, port: 1080}
      - {name: second, type: socks5, server: 203.0.113.2, port: 1080}
proxy-groups:
  - {name: active, type: select, use: [sample]}
rules: ["MATCH,active"]
`
	if err := os.WriteFile(runningConfigPath(), []byte(base), 0600); err != nil {
		t.Fatal(err)
	}
	if err := applyConfig(&SetupParams{SelectedMap: map[string]string{"active": "second"}}); err != nil {
		t.Fatal(err)
	}
	before, src := currentConfig, tunnel.ProvidersSnapshot()["sample"]
	want := map[string][]string{"active": {"first", "second"}}
	try := func(candidate string, expected map[string][]string) extensionSetupReceipt {
		digest := fmt.Sprintf("%x", sha256.Sum256([]byte(candidate)))
		path := runningConfigPath() + "." + digest + ".candidate"
		if err := os.WriteFile(path, []byte(candidate), 0600); err != nil {
			t.Fatal(err)
		}
		args, err := json.Marshal(map[string]any{"digest": digest, "previous": want, "expected": expected, "params": SetupParams{}})
		if err != nil {
			t.Fatal(err)
		}
		wire := handleMethodCall(&MethodCall{ID: "fixture", Method: extensionSetupMethod, Arguments: args})
		var reply struct {
			Result extensionSetupReceipt
			Error  *MethodError
		}
		if json.Unmarshal(wire, &reply) != nil || reply.Error != nil || reply.Result.Digest != digest {
			t.Fatal("unverified setup receipt", reply.Error)
		}
		result := reply.Result
		return result
	}
	for _, candidate := range []string{"proxies: [unterminated", "tun: {enable: false}\nproxy-groups: [{name: active, type: select, proxies: [REJECT]}]\n"} {
		r := try(candidate, want)
		group, ok := adapterAs[pickableGroup](lookupProxy("active"))
		data, err := os.ReadFile(runningConfigPath())
		if r.Applied || !r.Restored || currentConfig != before || src != tunnel.ProvidersSnapshot()["sample"] || !includesGroups(activeGroupMembers(), want) || !ok || group.Now() != "second" || err != nil || string(data) != base {
			t.Fatal("rollback incomplete", r, activeGroupMembers())
		}
	}
	r := try("tun: {enable: false}\nproxy-groups: [{name: revised, type: select, proxies: [REJECT]}]\n", map[string][]string{"revised": {"REJECT"}})
	if !r.Applied || r.Restored || lookupProxy("revised") == nil {
		t.Fatal(r)
	}
}
func TestBatchExpiredJobReceipt(t *testing.T) {
	_, err := extensionBatch(batchCommand{Op: "resume", JobRef: "expired"})
	if m, ok := err.(*MethodError); !ok || m.Code != "job_expired" {
		t.Fatal(err)
	}
}
