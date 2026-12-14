// Package turnablecore — gomobile-биндинг клиента Turnable для iOS.
//
// Turnable — это транспорт, а не VPN: клиент слушает локальный порт и гонит
// TCP/UDP через VK TURN/SFU. Для wireturn-профилей sing-box поднимает
// wireguard-endpoint на этот локальный порт (127.0.0.1:9000), а Turnable
// доставляет пакеты до WG-сервера. Капча в браузере на iOS пока не поддерживается,
// поэтому интерактивный режим выключен.
package turnablecore

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"

	// Фиксирует пакет bind в go.mod: gomobile bind ищет его через граф модуля таргета,
	// а не через свой собственный — без этого «no Go package in github.com/sagernet/gomobile/bind».
	_ "github.com/sagernet/gomobile"

	"github.com/theairblow/turnable/pkg/common"
	"github.com/theairblow/turnable/pkg/config"
	"github.com/theairblow/turnable/pkg/engine"
	"github.com/theairblow/turnable/pkg/flags"
	// Регистрирует обработчики connecton/platform/protocol/transport: без этого
	// config.ParseClientConfig падает на пустом ConnectionsHolder.
	_ "github.com/theairblow/turnable/pkg/init"
)

// LogSink реализуется на стороне Swift: строки лога уходят в UI.
type LogSink interface {
	WriteLog(message string)
}

var (
	mu       sync.Mutex
	client   *engine.TurnableClient
	listenAt string

	sinkMu sync.Mutex
	sink   LogSink
)

// Setup готовит окружение. basePath — каталог приложения (Application Support).
func Setup(basePath string) error {
	if basePath != "" {
		if err := os.MkdirAll(filepath.Join(basePath, "turnable"), 0o755); err != nil {
			return fmt.Errorf("create turnable dir: %w", err)
		}
	}
	// Браузера для капчи на iOS нет — только неинтерактивный режим.
	// Уровень лога в 0.10.x — флаг: debug показывает, какой профиль отправлен
	// и почему VK ответил ERROR_LIMIT.
	_ = flags.Set("logging.min_level", "debug")
	return nil
}

// SetLogSink подписывает приёмник логов (можно передать nil, чтобы отписаться).
func SetLogSink(s LogSink) {
	sinkMu.Lock()
	sink = s
	sinkMu.Unlock()
}

// Version возвращает версию движка для UI.
func Version() string { return "turnable v0.8.7" }

// IsRunning сообщает, поднят ли клиент.
func IsRunning() bool {
	mu.Lock()
	defer mu.Unlock()
	return client != nil
}

// normalizeClientConfig приводит панельные конфиги к текущему формату:
// платформа обязана совпадать с зарегистрированным ID (vk.com / vkteams),
// старые алиасы («vk», «vk-turn») переписываем. routes в 0.10.x — объект,
// панели пишут так же, конвертация больше не нужна.
func normalizeClientConfig(raw string) string {
	var generic map[string]any
	if err := json.Unmarshal([]byte(raw), &generic); err != nil {
		return raw // не JSON — пусть парсер скажет свою ошибку
	}
	fixPlatforms := func(platforms any) {
		plats, ok := platforms.(map[string]any)
		if !ok {
			return
		}
		for _, pv := range plats {
			entry, ok := pv.(map[string]any)
			if !ok {
				continue
			}
			pid, _ := entry["platform"].(string)
			switch pid {
			case "vk", "vk-turn", "vk.com":
				entry["platform"] = "vk.com"
			case "vkteams", "vk-teams":
				entry["platform"] = "vkteams"
			case "":
				entry["platform"] = "vk.com"
			}
		}
	}
	if servers, ok := generic["servers"].(map[string]any); ok {
		for _, sv := range servers {
			if server, ok := sv.(map[string]any); ok {
				fixPlatforms(server["platforms"])
			}
		}
	}
	if plats, ok := generic["platforms"].(map[string]any); ok {
		fixPlatforms(plats)
	}
	if pid, ok := generic["platform_id"].(string); ok {
		if pid != "vk.com" {
			generic["platform_id"] = "vk.com"
		}
	} else {
		generic["platform_id"] = "vk.com"
	}
	normalized, err := json.Marshal(generic)
	if err != nil {
		return raw
	}
	return string(normalized)
}

// Start поднимает клиента с JSON-конфигом Turnable (тот, что панель кладёт в wireturn).
// listenAddr — локальный адрес, куда будет смотреть sing-box (обычно 127.0.0.1:9000).
func Start(configJSON string, listenAddr string) (err error) {
	// Паника в Go роняла всё приложение: превращаем её в ошибку.
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("turnable panic: %v", r)
		}
	}()
	mu.Lock()
	defer mu.Unlock()

	if client != nil {
		return fmt.Errorf("turnable уже запущен")
	}
	raw := strings.TrimSpace(configJSON)
	if raw == "" {
		return fmt.Errorf("пустой конфиг Turnable")
	}
	cfg, err := config.ParseClientConfig([]byte(normalizeClientConfig(raw)))
	if err != nil {
		return fmt.Errorf("parse config: %w", err)
	}
	// v0.10.x: цель резолвится через Switcher — он валидирует платформу
	// и умеет сам переключаться между серверами и платформами подписки.
	switcher, first, err := cfg.Switcher("", "", false, nil)
	if err != nil {
		return fmt.Errorf("resolve target: %w", err)
	}
	if strings.TrimSpace(listenAddr) == "" {
		listenAddr = "127.0.0.1:9000"
	}

	// onSwitch — автоматическое переключение платформы/сервера, когда
	// у текущей исчерпаны ретраи (fallback из конфига панели).
	instance := engine.NewSwitchingClient(first, func(exhausted *config.ClientTarget) (*config.ClientTarget, error) {
		return switcher.Next(exhausted)
	})
	instance.SetLogger(slog.New(sinkHandler{}))
	if err := instance.Start([]string{listenAddr}); err != nil {
		return fmt.Errorf("start: %w", err)
	}
	client = instance
	listenAt = listenAddr
	return nil
}

// Stop гасит клиента и освобождает локальный порт.
func Stop() (err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("turnable panic: %v", r)
		}
	}()
	mu.Lock()
	defer mu.Unlock()
	if client == nil {
		return nil
	}
	err = client.Stop()
	client = nil
	listenAt = ""
	return err
}

// ListenAddress возвращает адрес, на котором слушает клиент (для лога и проверок).
func ListenAddress() string {
	mu.Lock()
	defer mu.Unlock()
	return listenAt
}

type sinkHandler struct{}

func (sinkHandler) Enabled(context.Context, slog.Level) bool { return true }

func (sinkHandler) Handle(_ context.Context, record slog.Record) error {
	sinkMu.Lock()
	target := sink
	sinkMu.Unlock()
	if target == nil {
		return nil
	}
	var line strings.Builder
	line.WriteString(record.Message)
	record.Attrs(func(attr slog.Attr) bool {
		line.WriteString(" ")
		line.WriteString(attr.Key)
		line.WriteString("=")
		line.WriteString(attr.Value.String())
		return true
	})
	target.WriteLog(line.String())
	return nil
}

func (sinkHandler) WithAttrs([]slog.Attr) slog.Handler { return sinkHandler{} }

func (sinkHandler) WithGroup(string) slog.Handler { return sinkHandler{} }
