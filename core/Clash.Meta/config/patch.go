package config

import "sync"

var (
	proxyNameList   []string
	proxyNameListMu sync.RWMutex
)

// ValidateCandidate 完整解析候选配置，但不向并发读取的客户端发布代理名。
func ValidateCandidate(buf []byte) error {
	raw, err := UnmarshalRawConfig(buf)
	if err != nil {
		return err
	}
	raw.skipProxyNamePublish = true
	_, err = ParseRawConfig(raw)
	return err
}

func GetProxyNameList() []string {
	proxyNameListMu.RLock()
	defer proxyNameListMu.RUnlock()
	return proxyNameList
}

func SetProxyNameList(list []string) {
	proxyNameListMu.Lock()
	defer proxyNameListMu.Unlock()
	proxyNameList = list
}
