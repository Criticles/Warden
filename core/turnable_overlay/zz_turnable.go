// Оверлей: биндинг клиента Turnable внутри пакета libbox.
//
// Почему так, а не отдельным фреймворком: gomobile-фреймворки нельзя линковать
// по два в один процесс — каждый тянет свой Go runtime, и приложение падает
// на старте. Поэтому второй биндинг живёт в том же пакете, что и ядро.
//
// Этот файл копируется в experimental/libbox клонированного форка при сборке
// (см. .github/workflows/ios.yml) и в дереве sing-box не хранится.
package libbox

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"strings"
	"sync"

	"github.com/theairblow/turnable/pkg/common"
	"github.com/theairblow/turnable/pkg/config"
	"github.com/theairblow/turnable/pkg/engine"
	"github.com/theairblow/turnable/pkg/flags"
	_ "github.com/theairblow/turnable/pkg/init"
)

// LibboxLogSink реализуется на стороне клиента (Swift/Kotlin).
type LibboxLogSink interface {
	WriteLog(message string)
}

var (
	turnableMu       sync.Mutex
	turnableClient   *engine.TurnableClient
	turnableListen   string
	turnableSinkMu   sync.Mutex
	turnableLogSink  LibboxLogSink
)

// TurnableSetup готовит транспорт: неинтерактивный режим (браузера для капчи на iOS нет).
//
// debug включает подробный журнал Turnable: какой профиль отправлен, ответы VK,
// отпечаток браузера. По умолчанию выключен — в отладочном выводе видно лишнее,
// в том числе параметры конфигурации сервера, а журнал доступен пользователю.
func TurnableSetup(basePath string, debug bool) error {
	// Уровень лога в 0.10.x — флаг: Set применяет его к slog-обработчику common.
	// Debug показывает, какой профиль отправлен и почему VK ответил ERROR_LIMIT.
	_ = basePath
	if debug {
		_ = flags.Set("logging.min_level", "debug")
	} else {
		_ = flags.Set("logging.min_level", "info")
	}
	return nil
}

// TurnableSetLogSink подписывает приёмник логов Turnable.
func TurnableSetLogSink(sink LibboxLogSink) {
	turnableSinkMu.Lock()
	turnableLogSink = sink
	turnableSinkMu.Unlock()
}

// TurnableIsRunning сообщает, поднят ли транспорт.
func TurnableIsRunning() bool {
	turnableMu.Lock()
	defer turnableMu.Unlock()
	return turnableClient != nil
}

// TurnableListenAddress возвращает адрес, на котором слушает транспорт.
func TurnableListenAddress() string {
	turnableMu.Lock()
	defer turnableMu.Unlock()
	return turnableListen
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

// TurnableStart поднимает клиент Turnable по JSON-конфигу из wireturn-профиля.
func TurnableStart(configJSON string, listenAddr string) (err error) {
	// Паника в Go роняла всё приложение: превращаем её в ошибку.
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("turnable panic: %v", r)
		}
	}()
	turnableMu.Lock()
	defer turnableMu.Unlock()

	if turnableClient != nil {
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
	instance.SetLogger(slog.New(turnableSinkHandler{}))
	if err := instance.Start([]string{listenAddr}); err != nil {
		return fmt.Errorf("start: %w", err)
	}
	turnableClient = instance
	turnableListen = listenAddr
	return nil
}

// TurnableStop гасит транспорт и освобождает порт.
func TurnableStop() (err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("turnable panic: %v", r)
		}
	}()
	turnableMu.Lock()
	defer turnableMu.Unlock()
	if turnableClient == nil {
		return nil
	}
	err = turnableClient.Stop()
	turnableClient = nil
	turnableListen = ""
	return err
}

type turnableSinkHandler struct{}

func (turnableSinkHandler) Enabled(context.Context, slog.Level) bool { return true }

func (turnableSinkHandler) Handle(_ context.Context, record slog.Record) error {
	turnableSinkMu.Lock()
	target := turnableLogSink
	turnableSinkMu.Unlock()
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

func (turnableSinkHandler) WithAttrs([]slog.Attr) slog.Handler { return turnableSinkHandler{} }

func (turnableSinkHandler) WithGroup(string) slog.Handler { return turnableSinkHandler{} }
