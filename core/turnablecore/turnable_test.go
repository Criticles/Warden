package turnablecore

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/theairblow/turnable/pkg/config"
)

// Контракт с v0.10.10: ParseClientConfig декодирует через DisallowUnknownFields,
// а поля platform_id в ClientConfig больше нет (осталось с эпохи 0.9).
// Нормализатор не имеет права его подставлять — иначе любой старт клиента
// падает «unknown field "platform_id"» в рантайме на устройстве.
// Регресс: 0d84b5f вводил подстановку, при апгрейде на 0.10 (1932dd0) её не убрали.
func TestNormalizeClientConfigKeepsPlatformIDOut(t *testing.T) {
	normalized := normalizeClientConfig(mustClientConfigJSON(t))
	if strings.Contains(normalized, "platform_id") {
		t.Fatalf("нормализатор вставил platform_id: %s", normalized)
	}
	if _, err := config.ParseClientConfig([]byte(normalized)); err != nil {
		t.Fatalf("нормализованный конфиг не парсится v0.10.10: %v\n%s", err, normalized)
	}
}

// Замена platform_id убрана, но нормализация псевдонимов платформ внутри
// servers.*.platforms обязана остаться: панель пишет «vk»/«vk-turn»/«vk-teams»,
// ядро знает только канонические vk.com/vkteams.
func TestNormalizeClientConfigFixesPlatformAliases(t *testing.T) {
	cfg := map[string]any{
		"type": "relay",
		"uuid": "11111111-1111-4111-8111-111111111111",
		"servers": map[string]any{
			"s1": map[string]any{
				"gateway": "turn.example.com:3478",
				"platforms": map[string]any{
					"e1": map[string]any{"platform": "vk"},
					"e2": map[string]any{"platform": "vk-teams"},
				},
			},
		},
		"routes": map[string]any{
			"r1": map[string]any{"socket": "udp", "port_hint": 8080},
		},
	}
	raw, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	normalized := normalizeClientConfig(string(raw))

	var out map[string]any
	if err := json.Unmarshal([]byte(normalized), &out); err != nil {
		t.Fatalf("нормализованный вывод не JSON: %v", err)
	}
	if _, ok := out["platform_id"]; ok {
		t.Fatalf("platform_id не должен появиться в выводе: %s", normalized)
	}
	servers := out["servers"].(map[string]any)
	s1 := servers["s1"].(map[string]any)
	plats := s1["platforms"].(map[string]any)
	if got := plats["e1"].(map[string]any)["platform"]; got != "vk.com" {
		t.Errorf("vk → %v, ждали vk.com", got)
	}
	if got := plats["e2"].(map[string]any)["platform"]; got != "vkteams" {
		t.Errorf("vk-teams → %v, ждали vkteams", got)
	}
	if _, err := config.ParseClientConfig([]byte(normalized)); err != nil {
		t.Fatalf("нормализованный конфиг не парсится v0.10.10: %v", err)
	}
}

// Полноценный клиентский конфиг 0.10, собранный через официальные типы:
// ParseClientConfig гоняется над тем, что реально уходит в TurnableStart.
func mustClientConfigJSON(t *testing.T) string {
	t.Helper()
	cfg := config.ClientConfig{
		Type: config.TypeRelay,
		UUID: "11111111-1111-4111-8111-111111111111",
		Servers: map[string]config.ClientServer{
			"s1": {
				Gateway: "turn.example.com:3478",
				Cloak:   "srtp",
				Platforms: config.PlatformsFrom(map[string]config.PlatformEntry{
					"vkteams-turn": {Platform: "vkteams", Public: true},
				}),
			},
		},
		Routes: map[string]config.ClientRoute{
			"r1": {Socket: "udp", PortHint: 8080},
		},
	}
	b, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}
